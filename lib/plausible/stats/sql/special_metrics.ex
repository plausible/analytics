defmodule Plausible.Stats.SQL.SpecialMetrics do
  @moduledoc """
  This module defines how special metrics like `conversion_rate` and
  `percentage` are calculated.
  """

  use Plausible.Stats.SQL.Fragments

  alias Plausible.Stats.{Base, Query, SQL, Filters}

  import Ecto.Query
  import Plausible.Stats.Util

  @special_metrics [
    :percentage,
    :conversion_rate,
    :group_conversion_rate,
    :scroll_depth,
    :exit_rate
  ]

  # Metrics computed from other metrics of the same query. ClickHouse lets a
  # SELECT refer to its own aliases; Postgres does not, so the query is first
  # wrapped in a subquery and these metrics refer to its columns.
  @derived_metrics [:percentage, :conversion_rate, :scroll_depth, :exit_rate]

  def add(q, site, query) do
    q =
      if Enum.any?(@derived_metrics, &(&1 in query.metrics)) do
        wrap_in_subquery(q)
      else
        q
      end

    Enum.reduce(@special_metrics, q, fn special_metric, q ->
      if special_metric in query.metrics do
        add_special_metric(q, special_metric, site, query)
      else
        q
      end
    end)
  end

  defp add_special_metric(q, :percentage, site, query) do
    total_query =
      query
      |> remove_filters_ignored_in_totals_query()
      |> Query.set(
        dimensions: [],
        include_imported: query.include_imported,
        pagination: nil
      )

    total = total_visitors_value(site, total_query, query.include_imported)

    q
    |> select_merge_as([e], %{
      total_visitors: fragment("?::bigint", ^total),
      percentage:
        fragment(
          "CASE WHEN ?::bigint > 0 THEN round((?)::numeric / ?::bigint * 100, 2)::float8 ELSE NULL END",
          ^total,
          e.visitors,
          ^total
        )
    })
  end

  # Adds conversion_rate metric to query, calculated as
  # X / Y where Y is the same breakdown value without goal or props
  # filters.
  defp add_special_metric(q, :conversion_rate, site, query) do
    total_query =
      query
      |> Query.remove_top_level_filters(["event:goal", "event:props"])
      |> remove_filters_ignored_in_totals_query()
      |> Query.set(
        dimensions: [],
        include_imported: query.include_imported,
        preloaded_goals: Map.put(query.preloaded_goals, :matching_toplevel_filters, []),
        pagination: nil
      )

    total = total_visitors_value(site, total_query, query.include_imported)

    q
    |> select_merge_as([e], %{
      total_visitors: fragment("?::bigint", ^total),
      conversion_rate:
        fragment(
          "CASE WHEN ?::bigint > 0 THEN round((?)::numeric / ?::bigint * 100, 2)::float8 ELSE 0 END",
          ^total,
          e.visitors,
          ^total
        )
    })
  end

  # This function injects a group_conversion_rate metric into
  # a dimensional query. It is calculated as X / Y, where:
  #
  #   * X is the number of conversions for a set of dimensions
  #     result (conversion = number of visitors who
  #     completed the filtered goal with the filtered
  #     custom properties).
  #
  #  * Y is the number of all visitors for this set of dimensions
  #    result without the `event:goal` and `event:props:*`
  #    filters.
  defp add_special_metric(q, :group_conversion_rate, site, query) do
    group_totals_query =
      query
      |> Query.remove_top_level_filters(["event:goal", "event:props"])
      |> remove_filters_ignored_in_totals_query()
      |> Query.set(
        metrics: [:visitors],
        order_by: [],
        include_imported: query.include_imported,
        preloaded_goals: Map.put(query.preloaded_goals, :matching_toplevel_filters, []),
        pagination: nil
      )

    from(e in subquery(q),
      left_join: c in subquery(SQL.QueryBuilder.build(group_totals_query, site)),
      on: ^SQL.QueryBuilder.build_group_by_join(query)
    )
    |> select_merge_as([e, c], %{
      total_visitors: fragment("COALESCE(?, 0)", c.visitors),
      group_conversion_rate:
        fragment(
          "CASE WHEN ? > 0 THEN round((?)::numeric / ? * 100, 2)::float8 ELSE 0 END",
          c.visitors,
          e.visitors,
          c.visitors
        )
    })
    |> select_join_fields(query, query.dimensions, e)
    |> select_join_fields(query, List.delete(query.metrics, :group_conversion_rate), e)
  end

  defp add_special_metric(q, :scroll_depth, _site, query) do
    max_per_session_q =
      Base.base_event_query(query)
      |> where([e], e.name == "engagement" and e.scroll_depth <= 100)
      |> select([e], %{
        session_id: e.session_id,
        max_scroll_depth: max(e.scroll_depth)
      })
      |> SQL.QueryBuilder.build_group_by(:events, query)
      |> group_by([e], e.session_id)

    dim_shortnames = Enum.map(query.dimensions, fn dim -> shortname(query, dim) end)

    dim_select =
      dim_shortnames
      |> Enum.map(fn dim -> {dim, dynamic([p], field(p, ^dim))} end)
      |> Map.new()

    dim_group_by =
      dim_shortnames
      |> Enum.map(fn dim -> dynamic([p], field(p, ^dim)) end)

    total_scroll_depth_q =
      subquery(max_per_session_q)
      |> select([], %{})
      |> select_merge_as([p], %{
        # Note: No need to upscale sample size here since it would end up cancelling out due to the result being an average
        total_scroll_depth: fragment("COALESCE(sum(?), 0)", p.max_scroll_depth),
        total_scroll_depth_visits: fragment("count(DISTINCT ?)", p.session_id)
      })
      |> select_merge(^dim_select)
      |> group_by(^dim_group_by)

    join_on_dim_condition =
      if dim_shortnames == [] do
        true
      else
        dim_shortnames
        |> Enum.map(fn dim -> dynamic([e, ..., s], field(e, ^dim) == field(s, ^dim)) end)
        # credo:disable-for-next-line Credo.Check.Refactor.Nesting
        |> Enum.reduce(fn condition, acc -> dynamic([], ^acc and ^condition) end)
      end

    joined_q =
      join(q, :left, [e], s in subquery(total_scroll_depth_q), on: ^join_on_dim_condition)

    if query.include_imported do
      joined_q
      |> select_merge_as([e, ..., s], %{
        scroll_depth:
          fragment(
            """
            CASE WHEN COALESCE(?, 0) + COALESCE(?, 0) > 0
              THEN round((COALESCE(?, 0) + COALESCE(?, 0))::float8 / (COALESCE(?, 0) + COALESCE(?, 0)))::integer
              ELSE NULL END
            """,
            s.total_scroll_depth_visits,
            e.__imported_total_scroll_depth_visits,
            s.total_scroll_depth,
            e.__imported_total_scroll_depth,
            s.total_scroll_depth_visits,
            e.__imported_total_scroll_depth_visits
          )
      })
    else
      joined_q
      |> select_merge_as([..., s], %{
        scroll_depth:
          fragment(
            "CASE WHEN ? > 0 THEN round((?)::float8 / ?)::integer ELSE NULL END",
            s.total_scroll_depth_visits,
            s.total_scroll_depth,
            s.total_scroll_depth_visits
          )
      })
    end
  end

  # Selects exit_rate into the query, calculated as X / Y, where X is the
  # total number of exits from a page (i.e. the number of sessions with a
  # specific exit page), and Y is the total pageviews on that page.
  defp add_special_metric(q, :exit_rate, site, query) do
    total_pageviews_query =
      query
      |> Query.remove_top_level_filters(["visit:exit_page"])
      |> remove_filters_ignored_in_totals_query()
      |> Query.set(
        pagination: nil,
        order_by: [],
        metrics: [:pageviews],
        include_imported: query.include_imported,
        dimensions: ["event:page"]
      )

    joined_q =
      q
      |> join(:left, [e], p in subquery(SQL.QueryBuilder.build(total_pageviews_query, site)),
        on:
          field(e, ^shortname(query, "visit:exit_page")) ==
            field(p, ^shortname(total_pageviews_query, "event:page"))
      )

    joined_q
    |> select_merge_as([e, ..., p], %{
      exit_rate:
        fragment(
          "CASE WHEN ? > 0 THEN round((?)::numeric / ? * 100, 1)::float8 ELSE NULL END",
          p.pageviews,
          e.__internal_visits,
          p.pageviews
        )
    })
  end

  # `total_visitors_subquery` returns a subquery which selects `total_visitors` -
  # the number used as the denominator in the calculation of `conversion_rate` and
  # `percentage` metrics.

  # Usually, when calculating the totals, a new query is passed into this function,
  # where certain filters (e.g. goal, props) are removed. That might make the query
  # able to include imported data. However, we always want to include imported data
  # only if it's included in the base query - otherwise the total will be based on
  # a different data set, making the metric inaccurate. This is why we're using an
  # explicit `include_imported` argument here.
  #
  # The total is the same for every panel of a dashboard (and every row of a
  # breakdown), so it runs as its own query, shared between the concurrent
  # requests of a dashboard load (see `Plausible.Stats.SharedQuery`), and goes
  # into the main query as a parameter.
  defp total_visitors_value(site, query, include_imported) do
    total_q =
      if include_imported do
        from(n in subquery(total_visitors(query)),
          cross_join: i in subquery(Plausible.Stats.Imported.total_imported_visitors(site, query)),
          select: fragment("COALESCE(?, 0) + COALESCE(?, 0)", n.total_visitors, i.total_visitors)
        )
      else
        from(n in subquery(total_visitors(query)), select: n.total_visitors)
      end

    case Plausible.Stats.SharedQuery.one(total_q, site.id, query) do
      nil -> 0
      %Decimal{} = total -> Decimal.to_integer(total)
      total when is_integer(total) -> total
    end
  end

  @doc """
  Wraps an (aggregating) query in a subquery that selects all of its columns,
  keeping their aliases, so further columns can be computed from them.
  """
  def wrap_in_subquery(q) do
    q = ensure_aggregated(q)

    Enum.reduce(select_keys(q), from(e in subquery(q), select: %{}), fn key, acc ->
      select_merge_as(acc, [e], %{key => field(e, ^key)})
    end)
  end

  # A query on a table without dimensions or aggregated metrics (e.g. only
  # scroll_depth requested) must still return exactly one row, like the
  # `any(...)` aggregates upstream uses on ClickHouse.
  defp ensure_aggregated(%Ecto.Query{group_bys: [], from: %{source: {table, _}}} = q)
       when is_binary(table) do
    select_merge(q, [], %{__internal_rows: fragment("count(*)")})
  end

  defp ensure_aggregated(q), do: q

  defp select_keys(%Ecto.Query{select: %Ecto.Query.SelectExpr{expr: expr}}),
    do: expr_keys(expr)

  defp expr_keys({:%{}, _, kvs}), do: Enum.map(kvs, fn {key, _} -> key end)
  defp expr_keys({:merge, _, [left, right]}), do: Enum.uniq(expr_keys(left) ++ expr_keys(right))
  defp expr_keys(_), do: []

  defp remove_filters_ignored_in_totals_query(query) do
    totals_query_filters =
      Filters.transform_filters(query.filters, fn
        [:ignore_in_totals_query, _] -> []
        filter -> [filter]
      end)

    Query.set(query, filters: totals_query_filters)
  end

  defp total_visitors(query) do
    Base.base_event_query(query)
    |> select([e], %{
      total_visitors: scale_sample(fragment("count(DISTINCT ?)", e.user_id))
    })
  end
end
