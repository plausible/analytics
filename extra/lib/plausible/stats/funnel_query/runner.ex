defmodule Plausible.Stats.FunnelQuery.Runner do
  @moduledoc """
  Executes a `%FunnelQuery{}` and its comparison query. Builds a
  `%FunnelQuery.Result{}`.
  """

  alias Plausible.Funnel

  import Ecto.Query
  import Plausible.Stats.SQL.Fragments

  alias Plausible.ClickhouseRepo
  alias Plausible.Stats.{Base, Comparisons, FunnelQuery}
  alias Plausible.Stats.Goal.Revenue

  @funnel_window_duration 86_400

  defstruct [
    :site,
    :main_query,
    :main_results,
    :comparison_query,
    :comparison_results
  ]

  def run(site, %FunnelQuery{} = funnel_query) do
    %__MODULE__{site: site, main_query: funnel_query}
    |> execute_main_query()
    |> add_comparison_query()
    |> execute_comparison_query()
    |> FunnelQuery.Result.from()
  end

  defp execute_main_query(%__MODULE__{main_query: funnel_query} = runner) do
    struct!(runner, main_results: evaluate(funnel_query))
  end

  defp add_comparison_query(%__MODULE__{main_query: funnel_query} = runner)
       when not is_nil(funnel_query.include.compare) do
    struct!(runner, comparison_query: Comparisons.get_comparison_query(funnel_query))
  end

  defp add_comparison_query(runner), do: runner

  defp execute_comparison_query(%__MODULE__{comparison_query: nil} = runner), do: runner

  defp execute_comparison_query(%__MODULE__{comparison_query: funnel_query} = runner) do
    struct!(runner, comparison_results: evaluate(funnel_query))
  end

  defp evaluate(%FunnelQuery{funnel: funnel} = query) do
    query
    |> compute(funnel)
    |> recompute_flexible(query, funnel)
  end

  defp recompute_flexible(final_funnel, query, %{funnel_type: :flexible} = funnel) do
    if length(Funnel.steps(funnel)) > 2 do
      short_funnel = convert_to_first_and_last(funnel)

      [_, last_step] =
        query
        |> compute(short_funnel)
        |> Map.fetch!(:steps)

      steps = List.replace_at(final_funnel.steps, -1, last_step)

      %{final_funnel | steps: steps}
    else
      final_funnel
    end
  end

  defp recompute_flexible(final_funnel, _query, _funnel),
    do: final_funnel

  defp convert_to_first_and_last(funnel) do
    steps = Funnel.steps(funnel)
    Funnel.swap(funnel, funnel_type: :sequential, steps: [List.first(steps), List.last(steps)])
  end

  defp revenue_steps(%FunnelQuery{} = query, steps) do
    if query.revenue_available do
      Enum.reject(steps, &is_nil(Funnel.as_goal(&1).currency))
    else
      []
    end
  end

  defp compute(query, funnel) do
    steps = Funnel.steps(funnel)
    revenue_steps = revenue_steps(query, steps)

    query
    |> FunnelQuery.to_core()
    |> Base.base_event_query()
    |> maybe_exclude_engagement_events(funnel)
    |> funnel_query(funnel, revenue_steps)
    # We pass the query struct to record query metadata for
    # the CH debug console.
    |> ClickhouseRepo.all(query: query)
    |> build_results(steps, revenue_steps)
  end

  # Performance optimization -- filter out engagement events
  # unless a scroll depth goal step needs them.
  defp maybe_exclude_engagement_events(q, funnel) do
    if Enum.any?(Funnel.goals(funnel), &(Plausible.Goal.type(&1) == :scroll)) do
      q
    else
      from(e in q, where: e.name != "engagement")
    end
  end

  defp funnel_query(query, funnel_definition, revenue_steps) do
    q_events =
      from(e in query,
        select: %{user_id: e.user_id, _sample_factor: fragment("any(_sample_factor)")},
        where: e.site_id == ^funnel_definition.site_id,
        group_by: e.user_id,
        order_by: [desc: fragment("step")]
      )
      |> select_funnel(funnel_definition)
      |> select_user_revenue(revenue_steps)

    from(f in subquery(q_events),
      select: %{step: f.step, visitors: total()},
      group_by: f.step
    )
    |> select_revenue_totals(revenue_steps)
  end

  defp select_user_revenue(db_query, []), do: db_query

  defp select_user_revenue(db_query, revenue_steps) do
    sums =
      Map.new(revenue_steps, fn step ->
        goal_condition = Plausible.Stats.Goals.goal_condition(Funnel.as_goal(step))

        {revenue_key(step),
         dynamic([e], fragment("sumIf(?, ?)", e.revenue_reporting_amount, ^goal_condition))}
      end)

    from(q in db_query, select_merge: ^sums)
  end

  defp select_revenue_totals(db_query, []), do: db_query

  defp select_revenue_totals(db_query, revenue_steps) do
    totals =
      Map.new(revenue_steps, fn step ->
        key = revenue_key(step)

        {key,
         dynamic(
           [f],
           fragment("toDecimal64(sum(?) * any(_sample_factor), 3)", field(f, ^key))
         )}
      end)

    from(q in db_query, select_merge: ^totals)
  end

  defp revenue_key(%{step_order: step_order}), do: :"revenue_#{step_order}"

  # The per-user sum runs for every buyer, even one that a strict order scored
  # below the step that holds their purchase. Such a buyer did not reach the step,
  # so the filter leaves their money out.
  defp revenue_totals(funnel_data, revenue_steps) do
    Map.new(revenue_steps, fn step ->
      key = revenue_key(step)

      total =
        funnel_data
        |> Enum.filter(&(&1.step >= step.step_order))
        |> Enum.reduce(Decimal.new(0), fn row, acc ->
          Decimal.add(acc, Map.get(row, key) || 0)
        end)

      {step.step_order, total}
    end)
  end

  defp select_funnel(db_query, funnel_definition) do
    window_funnel_steps =
      Enum.reduce(Funnel.goals(funnel_definition), nil, fn goal, acc ->
        goal_condition = Plausible.Stats.Goals.goal_condition(goal)

        if acc do
          dynamic([q], fragment("?, ?", ^acc, ^goal_condition))
        else
          dynamic([q], fragment("?", ^goal_condition))
        end
      end)

    dynamic_window_funnel =
      if funnel_definition.funnel_type == :strict do
        dynamic(
          [q],
          fragment(
            "windowFunnel(?, 'strict_order')(timestamp, ?)",
            @funnel_window_duration,
            ^window_funnel_steps
          )
        )
      else
        dynamic(
          [q],
          fragment("windowFunnel(?)(timestamp, ?)", @funnel_window_duration, ^window_funnel_steps)
        )
      end

    from(q in db_query,
      select_merge:
        ^%{
          step: dynamic_window_funnel
        }
    )
  end

  defp build_results(funnel_data, steps, revenue_steps) do
    [all_visitors, first_visitors | _] = reached = reached_visitors(funnel_data, length(steps))
    revenue_by_step = revenue_totals(funnel_data, revenue_steps)

    %{
      all_visitors: all_visitors,
      steps: build_steps(steps, reached, first_visitors, revenue_by_step)
    }
  end

  # ClickHouse returns the visitors by the last level that they reached
  # (level 0 for the visitors that did not enter the funnel). A visitor
  # that reached a level also reached all the levels before it. This
  # function returns a plain list of integers, where the value at each
  # index represents the number of visitors who reached that step.
  defp reached_visitors(funnel_data, step_count) do
    visitors_by_level = Map.new(funnel_data, &{&1.step, &1.visitors})

    for level <- 0..step_count do
      level..step_count
      |> Enum.map(&Map.get(visitors_by_level, &1, 0))
      |> Enum.sum()
    end
  end

  defp build_steps([], _reached, _first_visitors, _revenue_by_step), do: []

  defp build_steps(
         [step | steps],
         [previous_visitors | [visitors | _] = reached],
         first_visitors,
         revenue_by_step
       ) do
    revenue = Map.get(revenue_by_step, step.step_order)
    revenue_metrics = revenue_metrics(step, revenue, visitors)

    step_result =
      %{
        dropoff: previous_visitors - visitors,
        conversion_rate: percentage(visitors, first_visitors),
        conversion_rate_step: percentage(visitors, previous_visitors),
        visitors: visitors,
        name: to_string(Funnel.as_goal(step))
      }
      |> Map.merge(revenue_metrics)

    [step_result | build_steps(steps, reached, first_visitors, revenue_by_step)]
  end

  defp revenue_metrics(_step, nil = _revenue, _visitors), do: %{}

  defp revenue_metrics(step, revenue, visitors) do
    currency = Funnel.as_goal(step).currency

    %{
      revenue: Revenue.format_revenue_metric(revenue, currency),
      revenue_per_visitor: Revenue.format_revenue_metric(per_visitor(revenue, visitors), currency)
    }
  end

  defp per_visitor(_revenue, 0), do: Decimal.new(0)
  defp per_visitor(revenue, visitors), do: revenue |> Decimal.div(visitors) |> Decimal.round(3)

  defp percentage(_count, 0), do: 0.0
  defp percentage(count, total), do: Float.round(count / total * 100, 2)
end
