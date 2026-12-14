defmodule Plausible.Stats.SQL.QueryBuilder do
  @moduledoc false

  use Plausible
  use Plausible.Stats.SQL.Fragments

  import Ecto.Query
  import Plausible.Stats.Imported
  import Plausible.Stats.Util

  alias Plausible.Stats.{Query, QueryOptimizer, TableDecider, SQL}
  alias Plausible.Stats.SQL.Expression
  alias Plausible.Stats.Legacy.TimeOnPage

  require Plausible.Stats.SQL.Expression

  def build(query, site) do
    query
    |> QueryOptimizer.split()
    |> Enum.map(fn {table_type, table_query} ->
      q = build_table_query(table_type, site, table_query)
      {table_type, table_query, q}
    end)
    |> join_query_results(query)
    |> build_order_by(query)
    |> paginate(query.pagination)
    |> select_total_rows(query.include.total_rows)
  end

  def build_order_by(q, query, opts \\ []) do
    order_by = query.order_by || []
    ordered = Enum.map(order_by, fn {metric_or_dimension, _} -> metric_or_dimension end)

    # Postgres returns rows with equal sort keys in no particular order (ClickHouse
    # happens to be stable here), so break ties by the dimensions, ascending.
    tie_breakers =
      if Keyword.get(opts, :tie_breakers, true) do
        for dimension <- query.dimensions, dimension not in ordered, do: {dimension, :asc}
      else
        []
      end

    Enum.reduce(order_by ++ tie_breakers, q, &order_by_entry(&2, query, &1))
  end

  defp build_table_query(:events, site, events_query) do
    q =
      from(
        e in "events_v2",
        where: ^SQL.WhereBuilder.build(:events, events_query),
        select: ^select_event_metrics(events_query)
      )

    on_ee do
      q = Plausible.Stats.Sampling.add_query_hint(q, events_query)
    end

    q
    |> join_sessions_if_needed(events_query)
    |> build_group_by(:events, events_query)
    |> merge_imported(site, events_query)
    |> SQL.SpecialMetrics.add(site, events_query)
    |> TimeOnPage.merge_legacy_time_on_page(events_query)
  end

  defp build_table_query(:sessions, site, sessions_query) do
    q =
      from(
        e in "sessions_v2",
        where: ^SQL.WhereBuilder.build(:sessions, sessions_query),
        select: ^select_session_metrics(sessions_query)
      )

    on_ee do
      q = Plausible.Stats.Sampling.add_query_hint(q, sessions_query)
    end

    q
    |> join_events_if_needed(sessions_query)
    |> build_group_by(:sessions, sessions_query)
    |> merge_imported(site, sessions_query)
    |> SQL.SpecialMetrics.add(site, sessions_query)
  end

  defp join_sessions_if_needed(q, query) do
    if TableDecider.events_join_sessions?(query) do
      %{session: dimensions} = TableDecider.partition_dimensions(query)

      sessions_q =
        from(
          s in "sessions_v2",
          where: ^SQL.WhereBuilder.build(:sessions, query),
          where: s.sign == 1,
          select: %{session_id: s.session_id},
          group_by: s.session_id
        )

      # The session-only dimension columns are explicitly selected in joined
      # sessions table. This enables combining session-only dimensions (entry
      # and exit pages) with event-only metrics, like revenue.
      sessions_q =
        Enum.reduce(dimensions, sessions_q, fn dimension, acc ->
          Plausible.Stats.SQL.Expression.select_dimension_internal(acc, dimension)
        end)

      on_ee do
        sessions_q = Plausible.Stats.Sampling.add_query_hint(sessions_q, query)
      end

      if dimensions == [] do
        # Only filtering: a semi-join lets Postgres hash the sessions once for
        # all parallel workers instead of grouping them for every worker.
        semi_q = sessions_q |> exclude(:group_by) |> exclude(:select) |> select([s], s.session_id)
        from(e in q, where: e.session_id in subquery(semi_q))
      else
        from(
          e in q,
          join: sq in subquery(sessions_q),
          on: e.session_id == sq.session_id
        )
      end
    else
      q
    end
  end

  def join_events_if_needed(q, query) do
    if TableDecider.sessions_join_events?(query) do
      events_q =
        from(e in "events_v2",
          where: ^SQL.WhereBuilder.build(:events, query),
          select: %{
            session_id: fragment("DISTINCT ?", e.session_id)
          }
        )

      on_ee do
        events_q = Plausible.Stats.Sampling.add_query_hint(events_q, query)
      end

      events_q = events_q |> exclude(:select) |> select([e], e.session_id)
      from(s in q, where: s.session_id in subquery(events_q))
    else
      q
    end
  end

  defp select_event_metrics(query) do
    query.metrics
    |> Enum.map(&SQL.Expression.event_metric(&1, query))
    |> Enum.reduce(%{}, &Map.merge/2)
  end

  defp select_session_metrics(query) do
    query.metrics
    |> Enum.map(&SQL.Expression.session_metric(&1, query))
    |> Enum.reduce(%{}, &Map.merge/2)
  end

  def build_group_by(q, :events, query) do
    # Session-only dimensions are extracted from joined sessions table
    %{session: session_only_dimensions} = TableDecider.partition_dimensions(query)
    event_dimensions = query.dimensions -- session_only_dimensions

    q =
      Enum.reduce(event_dimensions, q, &dimension_group_by(&2, :events, query, &1))

    Enum.reduce(
      session_only_dimensions,
      q,
      &dimension_group_by_join(&2, query, &1)
    )
  end

  def build_group_by(q, :sessions, query) do
    Enum.reduce(query.dimensions, q, &dimension_group_by(&2, :sessions, query, &1))
  end

  defp dimension_group_by_join(q, query, dimension) do
    key = shortname(query, dimension)

    q
    |> Expression.select_dimension_from_join(key, dimension)
    |> group_by([], selected_as(^key))
  end

  defp dimension_group_by(q, :events, query, "event:goal" = dimension) do
    goal_join_data = Plausible.Stats.Goals.goal_join_data(query)

    key = shortname(query, dimension)

    q
    |> join(:inner_lateral, [e], goal in Expression.event_goal_join(goal_join_data), on: true)
    |> select_merge_as([..., goal], %{key => goal.goal})
    |> group_by([..., goal], goal.goal)
  end

  defp dimension_group_by(q, table, query, dimension) do
    key = shortname(query, dimension)

    q
    |> Expression.select_dimension(key, dimension, table, query)
    |> group_by([], selected_as(^key))
  end

  defp order_by_entry(q, query, {metric_or_dimension, order_direction}) do
    # ClickHouse sorts NULLs last in both directions; Postgres puts them first in DESC.
    order_direction = nulls_last(order_direction)

    order_by(
      q,
      [t],
      {
        ^order_direction,
        selected_as(^shortname(query, metric_or_dimension))
      }
    )
  end

  defp nulls_last(:asc), do: :asc_nulls_last
  defp nulls_last(:desc), do: :desc_nulls_last
  defp nulls_last(direction), do: direction

  # Only one table is being queried - skip joining!
  defp join_query_results([{_table_type, _query, q}], _main_query), do: q

  # Multiple tables: join results based on dimensions, select metrics from each and the appropriate dimensions.
  defp join_query_results(queries, main_query) do
    queries
    |> Enum.reduce(nil, fn
      {_table_type, query, q}, nil ->
        # Postgres: start from an empty select, otherwise every column of the
        # subquery is selected too and duplicate names make ORDER BY ambiguous.
        from(e in subquery(q), select: %{})
        |> select_join_metrics(query, query.metrics)

      {_table_type, query, q}, acc ->
        join(acc, main_query.sql_join_type, [], s in subquery(q),
          on: ^build_group_by_join(main_query)
        )
        |> select_join_metrics(query, query.metrics -- [:sample_percent])
    end)
    |> select_dimensions(main_query, queries)
  end

  # NOTE: Old queries do their own pagination
  defp paginate(q, nil = _pagination), do: q

  defp paginate(q, pagination) do
    q
    |> limit(^pagination.limit)
    |> offset(^pagination.offset)
  end

  defp select_total_rows(q, false = _include_total_rows), do: q

  defp select_total_rows(q, true = _include_total_rows) do
    q
    |> select_merge([], %{total_rows: fragment("count(*) over ()")})
  end

  def build_group_by_join(%Query{dimensions: []}), do: true

  def build_group_by_join(query) do
    query.dimensions
    |> Enum.map(fn dim ->
      dynamic([a, ..., b], field(a, ^shortname(query, dim)) == field(b, ^shortname(query, dim)))
    end)
    |> Enum.reduce(fn condition, acc -> dynamic([], ^acc and ^condition) end)
  end

  # Metrics that ClickHouse returns as NULL when there is no data. A row
  # missing from one side of a join gives NULL in Postgres but the column
  # default (0) in ClickHouse, so every other metric falls back to 0.
  @nullable_metrics [
    :time_on_page,
    :scroll_depth,
    :exit_rate,
    :percentage,
    :total_revenue,
    :average_revenue
  ]

  defp select_join_metrics(q, query, metrics) do
    Enum.reduce(metrics, q, fn
      metric, q when metric in @nullable_metrics ->
        select_merge_as(q, [..., x], %{
          shortname(query, metric) => field(x, ^shortname(query, metric))
        })

      metric, q ->
        select_merge_as(q, [..., x], %{
          shortname(query, metric) => fragment("COALESCE(?, 0)", field(x, ^shortname(query, metric)))
        })
    end)
  end

  defp select_dimensions(q, query, queries) do
    Enum.reduce(query.dimensions, q, fn dimension, q ->
      case select_from(dimension, query, queries) do
        :leftmost_table ->
          select_merge_as(q, [x], %{
            shortname(query, dimension) => field(x, ^shortname(query, dimension))
          })

        :rightmost_table ->
          select_merge_as(q, [..., x], %{
            shortname(query, dimension) => field(x, ^shortname(query, dimension))
          })
      end
    end)
  end

  defp select_from(dimension, query, queries) do
    smeared? = Enum.any?(queries, fn {_table_type, query, _q} -> query.smear_session_metrics end)

    cond do
      query.sql_join_type == :left -> :leftmost_table
      # We generally select dimensions from the left-most table. Only exception is time:minute/time:hour where
      # we use sessions table as smeared sessions are considered on-going during the whole period.
      dimension in ["time:minute", "time:hour"] and smeared? -> :rightmost_table
      true -> :leftmost_table
    end
  end
end
