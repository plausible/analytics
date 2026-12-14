defmodule Plausible.Stats.SQL.Expression do
  @moduledoc """
  This module is responsible for generating SQL/Ecto expressions
  for dimensions and metrics used in query SELECT statement.

  Each dimension and metric is tagged with with selected_as for easier
  usage down the line.
  """

  use Plausible
  use Plausible.Stats.SQL.Fragments

  import Ecto.Query

  alias Plausible.Stats.{Query, Filters, SQL}

  @no_ref "Direct / None"
  @no_channel "Direct"
  @not_set "(not set)"

  defmacrop field_or_blank_value(q, key, expr, empty_value) do
    quote do
      select_merge_as(unquote(q), [t], %{
        unquote(key) =>
          fragment(
            "CASE WHEN empty(?) THEN ? ELSE ? END",
            unquote(expr),
            unquote(empty_value),
            unquote(expr)
          )
      })
    end
  end

  # Postgres version of ClickHouse's `timeSlots(start, duration, size)`: one row
  # per `size`-second slot (aligned to the unix epoch) that the session overlaps.
  defmacrop time_slots(query, period_in_seconds) do
    quote do
      fragment(
        """
        SELECT generate_series(
          date_bin(make_interval(secs => ?), to_timezone(?, ?), timestamp '1970-01-01'),
          to_timezone(?, ?),
          make_interval(secs => ?)
        ) AS time_slot
        """,
        ^unquote(period_in_seconds),
        s.start,
        ^unquote(query).timezone,
        s.timestamp,
        ^unquote(query).timezone,
        ^unquote(period_in_seconds)
      )
    end
  end

  def select_dimension(q, key, "time:month", _table, query) do
    select_merge_as(q, [t], %{
      key =>
        fragment("date_trunc('month', to_timezone(?, ?))::date", t.timestamp, ^query.timezone)
    })
  end

  def select_dimension(q, key, "time:week", _table, query) do
    date_range = Query.date_range(query)

    select_merge_as(q, [t], %{
      key =>
        weekstart_not_before(
          to_timezone(t.timestamp, ^query.timezone),
          ^date_range.first
        )
    })
  end

  def select_dimension(q, key, "time:day", _table, query) do
    select_merge_as(q, [t], %{
      key => fragment("to_timezone(?, ?)::date", t.timestamp, ^query.timezone)
    })
  end

  def select_dimension(q, key, "time:hour", :sessions, query) when query.smear_session_metrics do
    # :TRICKY: ClickHouse timeSlots works off of unix epoch and is not
    #   timezone-aware. This means that for e.g. Asia/Katmandu (GMT+5:45)
    #   to work, we divide time into 15-minute buckets and later combine these
    #   via toStartOfHour
    q
    |> join(:inner_lateral, [s], time_slot in time_slots(query, 15 * 60),
      as: :time_slot,
      on: true
    )
    |> select_merge_as([s, time_slot: time_slot], %{
      key => fragment("date_trunc('hour', ?)", time_slot.time_slot)
    })
  end

  def select_dimension(q, key, "time:hour", _table, query) do
    select_merge_as(q, [t], %{
      key => fragment("date_trunc('hour', to_timezone(?, ?))", t.timestamp, ^query.timezone)
    })
  end

  # :NOTE: This is not exposed in Query APIv2
  def select_dimension(q, key, "time:minute", :sessions, query)
      when query.smear_session_metrics do
    q
    |> join(:inner_lateral, [s], time_slot in time_slots(query, 60),
      as: :time_slot,
      on: true
    )
    |> select_merge_as([s, time_slot: time_slot], %{
      key => fragment("?", time_slot.time_slot)
    })
  end

  # :NOTE: This is not exposed in Query APIv2
  def select_dimension(q, key, "time:minute", _table, query) do
    select_merge_as(q, [t], %{
      key => fragment("date_trunc('minute', to_timezone(?, ?))", t.timestamp, ^query.timezone)
    })
  end

  def select_dimension(q, key, "event:name", _table, _query),
    do: select_merge_as(q, [t], %{key => t.name})

  def select_dimension(q, key, "event:page", _table, _query),
    do: select_merge_as(q, [t], %{key => t.pathname})

  def select_dimension(q, key, "event:hostname", _table, _query),
    do: select_merge_as(q, [t], %{key => t.hostname})

  def select_dimension(q, key, "event:props:" <> property_name, _table, _query) do
    select_merge_as(q, [t], %{
      key =>
        fragment(
          "CASE WHEN NOT empty(?) THEN ? ELSE '(none)' END",
          get_by_key(t, :meta, ^property_name),
          get_by_key(t, :meta, ^property_name)
        )
    })
  end

  def select_dimension(q, key, "visit:entry_page", _table, _query),
    do: select_merge_as(q, [t], %{key => t.entry_page})

  def select_dimension(q, key, "visit:exit_page", _table, _query),
    do: select_merge_as(q, [t], %{key => t.exit_page})

  def select_dimension(q, key, "visit:utm_medium", _table, _query),
    do: field_or_blank_value(q, key, t.utm_medium, @not_set)

  def select_dimension(q, key, "visit:utm_source", _table, _query),
    do: field_or_blank_value(q, key, t.utm_source, @not_set)

  def select_dimension(q, key, "visit:utm_campaign", _table, _query),
    do: field_or_blank_value(q, key, t.utm_campaign, @not_set)

  def select_dimension(q, key, "visit:utm_content", _table, _query),
    do: field_or_blank_value(q, key, t.utm_content, @not_set)

  def select_dimension(q, key, "visit:utm_term", _table, _query),
    do: field_or_blank_value(q, key, t.utm_term, @not_set)

  def select_dimension(q, key, "visit:source", _table, _query),
    do: field_or_blank_value(q, key, t.source, @no_ref)

  def select_dimension(q, key, "visit:channel", _table, _query),
    do: field_or_blank_value(q, key, t.acquisition_channel, @no_channel)

  def select_dimension(q, key, "visit:referrer", _table, _query),
    do: field_or_blank_value(q, key, t.referrer, @no_ref)

  def select_dimension(q, key, "visit:device", _table, _query),
    do: field_or_blank_value(q, key, t.device, @not_set)

  def select_dimension(q, key, "visit:os", _table, _query),
    do: field_or_blank_value(q, key, t.os, @not_set)

  def select_dimension(q, key, "visit:os_version", _table, _query),
    do: field_or_blank_value(q, key, t.os_version, @not_set)

  def select_dimension(q, key, "visit:browser", _table, _query),
    do: field_or_blank_value(q, key, t.browser, @not_set)

  def select_dimension(q, key, "visit:browser_version", _table, _query),
    do: field_or_blank_value(q, key, t.browser_version, @not_set)

  def select_dimension(q, key, "visit:country", _table, _query),
    do: select_merge_as(q, [t], %{key => t.country})

  def select_dimension(q, key, "visit:region", _table, _query),
    do: select_merge_as(q, [t], %{key => t.region})

  def select_dimension(q, key, "visit:city", _table, _query),
    do: select_merge_as(q, [t], %{key => t.city})

  def select_dimension(q, key, "visit:country_name", _table, _query),
    do: select_merge_as(q, [t], %{key => t.country_name})

  def select_dimension(q, key, "visit:region_name", _table, _query),
    do: select_merge_as(q, [t], %{key => t.region_name})

  def select_dimension(q, key, "visit:city_name", _table, _query),
    do: select_merge_as(q, [t], %{key => t.city_name})

  def select_dimension_internal(q, "visit:entry_page") do
    select_merge_as(q, [t], %{
      entry_page: fragment("any_value(?)", field(t, :entry_page))
    })
  end

  def select_dimension_internal(q, "visit:entry_page_hostname") do
    select_merge_as(q, [t], %{
      entry_page_hostname: fragment("any_value(?)", field(t, :entry_page_hostname))
    })
  end

  def select_dimension_internal(q, "visit:exit_page") do
    # As exit page changes with every pageview event over the lifetime
    # of a session, only the most recent value must be considered.
    select_merge_as(q, [t], %{
      exit_page:
        fragment(
          "(array_agg(? ORDER BY ? DESC))[1]",
          field(t, :exit_page),
          field(t, :events)
        )
    })
  end

  def select_dimension_internal(q, "visit:exit_page_hostname") do
    select_merge_as(q, [t], %{
      exit_page_hostname:
        fragment(
          "(array_agg(? ORDER BY ? DESC))[1]",
          field(t, :exit_page_hostname),
          field(t, :events)
        )
    })
  end

  def select_dimension_internal(q, _dimension), do: q

  def select_dimension_from_join(q, key, "visit:entry_page"),
    do: select_merge_as(q, [..., t], %{key => t.entry_page})

  def select_dimension_from_join(q, key, "visit:entry_page_hostname"),
    do: select_merge_as(q, [..., t], %{key => t.entry_page_hostaname})

  def select_dimension_from_join(q, key, "visit:exit_page"),
    do: select_merge_as(q, [..., t], %{key => t.exit_page})

  def select_dimension_from_join(q, key, "visit:exit_page_hostname"),
    do: select_merge_as(q, [..., t], %{key => t.exit_page_hostname})

  def select_dimension_from_join(q, _key, _dimension), do: q

  def event_metric(:pageviews, _query) do
    wrap_alias([e], %{
      pageviews: scale_sample(fragment("count(*) FILTER (WHERE ? = 'pageview')", e.name))
    })
  end

  def event_metric(:events, _query) do
    wrap_alias([e], %{
      events: scale_sample(fragment("count(*) FILTER (WHERE ? != 'engagement')", e.name))
    })
  end

  def event_metric(:visitors, _query) do
    wrap_alias([e], %{
      visitors: scale_sample(fragment("count(DISTINCT ?)", e.user_id))
    })
  end

  def event_metric(:visits, _query) do
    wrap_alias([e], %{
      visits: scale_sample(fragment("count(DISTINCT ?)", e.session_id))
    })
  end

  on_ee do
    def event_metric(:total_revenue, _query) do
      wrap_alias(
        [e],
        %{
          total_revenue:
            fragment("round(sum(?), 3)", e.revenue_reporting_amount)
        }
      )
    end

    def event_metric(:average_revenue, _query) do
      wrap_alias(
        [e],
        %{
          average_revenue: fragment("round(avg(?), 3)", e.revenue_reporting_amount)
        }
      )
    end
  end

  def event_metric(:sample_percent, _query) do
    wrap_alias([], %{
      sample_percent: fragment("100")
    })
  end

  def event_metric(:percentage, _query), do: %{}
  def event_metric(:conversion_rate, _query), do: %{}
  def event_metric(:scroll_depth, _query), do: %{}
  def event_metric(:group_conversion_rate, _query), do: %{}
  def event_metric(:total_visitors, _query), do: %{}

  def event_metric(:time_on_page, query) do
    {total_time_on_page, total_time_on_page_visits} =
      case query.time_on_page_data do
        %{include_new_metric: false} ->
          # An aggregate (not a constant), so that the query stays an aggregation
          # even when time_on_page is the only metric.
          {dynamic([e], fragment("(0 * count(*))")), dynamic([e], fragment("(0 * count(*))"))}

        %{include_new_metric: true, cutoff: nil} ->
          {
            dynamic([e], fragment("COALESCE(sum(?), 0)::float8 / 1000", e.engagement_time)),
            dynamic(
              [e],
              fragment("count(DISTINCT ?) FILTER (WHERE ? = 'engagement')", e.session_id, e.name)
            )
          }

        %{include_new_metric: true, cutoff: cutoff} ->
          {
            dynamic(
              [e],
              fragment(
                "COALESCE(sum(?) FILTER (WHERE ? >= ?), 0)::float8 / 1000",
                e.engagement_time,
                e.timestamp,
                ^cutoff
              )
            ),
            dynamic(
              [e],
              fragment(
                "count(DISTINCT ?) FILTER (WHERE ? = 'engagement' and ? >= ?)",
                e.session_id,
                e.name,
                e.timestamp,
                ^cutoff
              )
            )
          }
      end

    selected =
      wrap_alias([e], %{
        __internal_total_time_on_page: ^total_time_on_page,
        __internal_total_time_on_page_visits: ^total_time_on_page_visits
      })

    if query.time_on_page_data.include_legacy_metric do
      selected
    else
      # Postgres cannot refer to other SELECT aliases, so the aggregates are
      # repeated (the planner computes identical aggregates only once).
      Map.merge(
        selected,
        wrap_alias([e], %{
          time_on_page: time_on_page(^total_time_on_page, ^total_time_on_page_visits)
        })
      )
    end
  end

  def event_metric(unknown, _query), do: raise("Unknown metric: #{unknown}")

  def session_metric(:bounce_rate, query) do
    # :TRICKY: If page is passed to query, we only count bounce rate where users _entered_ at page.
    event_page_filter = Filters.get_toplevel_filter(query, "event:page")
    condition = SQL.WhereBuilder.build_condition(:entry_page, event_page_filter)

    wrap_alias([], %{
      bounce_rate:
        fragment(
          # :TRICKY: Before PR #4493, we could have sessions where `sum(is_bounce * sign)`
          # is negative, leading to an underflow and >100% bounce rate. This works around
          # that issue.
          "COALESCE(greatest(round((sum(is_bounce * sign) FILTER (WHERE ?))::float8 / NULLIF(sum(sign) FILTER (WHERE ?), 0) * 100), 0), 0)::bigint",
          ^condition,
          ^condition
        ),
      __internal_visits: fragment("COALESCE(greatest(sum(sign), 0), 0)::bigint")
    })
  end

  def session_metric(:exit_rate, _query) do
    wrap_alias([s], %{
      __internal_visits: fragment("COALESCE(greatest(sum(sign), 0), 0)::bigint")
    })
  end

  def session_metric(:visits, query) when query.smear_session_metrics do
    wrap_alias([s], %{
      visits: scale_sample(fragment("count(DISTINCT ?)", s.session_id))
    })
  end

  def session_metric(:visits, _query) do
    wrap_alias([s], %{
      visits: scale_sample(fragment("greatest(sum(?), 0)", s.sign))
    })
  end

  def session_metric(:pageviews, _query) do
    wrap_alias([s], %{
      pageviews: scale_sample(fragment("greatest(sum(? * ?), 0)", s.sign, s.pageviews))
    })
  end

  def session_metric(:events, _query) do
    wrap_alias([s], %{
      events: scale_sample(fragment("greatest(sum(? * ?), 0)", s.sign, s.events))
    })
  end

  def session_metric(:visitors, _query) do
    wrap_alias([s], %{
      visitors: scale_sample(fragment("count(DISTINCT ?)", s.user_id))
    })
  end

  def session_metric(:visit_duration, _query) do
    wrap_alias([], %{
      visit_duration:
        fragment(
          "COALESCE(greatest(round(sum(duration * sign)::float8 / NULLIF(sum(sign), 0)), 0), 0)::bigint"
        ),
      __internal_visits: fragment("COALESCE(greatest(sum(sign), 0), 0)::bigint")
    })
  end

  def session_metric(:views_per_visit, _query) do
    wrap_alias([s], %{
      views_per_visit:
        fragment(
          "COALESCE(greatest(round(sum(? * ?)::numeric / NULLIF(sum(?), 0), 2), 0), 0)::float8",
          s.sign,
          s.pageviews,
          s.sign
        ),
      __internal_visits: fragment("COALESCE(greatest(sum(sign), 0), 0)::bigint")
    })
  end

  def session_metric(:sample_percent, _query) do
    wrap_alias([], %{
      sample_percent: fragment("100")
    })
  end

  def session_metric(:percentage, _query), do: %{}
  def session_metric(:conversion_rate, _query), do: %{}
  def session_metric(:group_conversion_rate, _query), do: %{}

  @doc """
  The fragment matches events to goals by:
  1. Checking if the pathname matches the goal's page regex pattern
  2. Verifying the event name matches the expected name for the goal type
  3. Validating scroll depth is within threshold (for scroll goals)
  4. Ensuring all custom properties match (if any are defined on the goal)

  Returns one row (`goal`: the goal index) per goal the event matches. Used as
  a lateral join source (upstream ARRAY JOINs a ClickHouse array instead).
  """
  defmacro event_goal_join(goal_join_data) do
    quote do
      fragment(
        """
        SELECT g.idx AS goal
        FROM unnest(?, ?, ?, ?, ?) AS g(regex, expected_name, threshold, idx, props)
        WHERE ? ~ g.regex
          AND ? = g.expected_name
          AND ? BETWEEN g.threshold AND 100
          AND NOT EXISTS (
            SELECT 1 FROM jsonb_each_text(g.props) AS p
            WHERE COALESCE((?)[array_position(?, p.key)], '') <> p.value
          )
        """,
        type(^unquote(goal_join_data).page_regexes, {:array, :string}),
        type(^unquote(goal_join_data).event_names_by_type, {:array, :string}),
        type(^unquote(goal_join_data).scroll_thresholds, {:array, :integer}),
        type(^unquote(goal_join_data).indices, {:array, :integer}),
        type(
          ^Enum.zip_with(
            unquote(goal_join_data).custom_props_keys,
            unquote(goal_join_data).custom_props_values,
            fn keys, values -> keys |> Enum.zip(values) |> Map.new() end
          ),
          {:array, :map}
        ),
        e.pathname,
        e.name,
        e.scroll_depth,
        field(e, :"meta.value"),
        field(e, :"meta.key")
      )
    end
  end
end
