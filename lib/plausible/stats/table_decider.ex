defmodule Plausible.Stats.TableDecider do
  @moduledoc """
  This module contains logic for deciding which tables need to be queried given a query
  and metrics, with the purpose of reducing the number of queries and JOINs needed to perform.
  """

  use Plausible

  import Enum, only: [empty?: 1]

  import Plausible.Stats.Filters,
    only: [dimensions_used_in_filters: 1, filtering_on_dimension?: 2]

  alias Plausible.Stats.{Query, QueryCore, QueryError}

  @revenue_metrics on_ee(do: Plausible.Stats.Goal.Revenue.revenue_metrics(), else: [])

  def events_join_sessions?(%QueryCore{} = query_core) do
    session_dims_in_filters?(query_core.filters)
  end

  def events_join_sessions?(query) do
    session_dims? =
      Enum.any?(query.dimensions, &(dimension_partitioner(&1) == :session))

    session_dims? or session_dims_in_filters?(query.filters)
  end

  defp session_dims_in_filters?(filters) do
    filters
    |> dimensions_used_in_filters()
    |> Enum.any?(&(dimension_partitioner(&1) == :session))
  end

  def sessions_join_events?(query) do
    query.filters
    |> dimensions_used_in_filters()
    |> Enum.any?(&(dimension_partitioner(&1) == :event))
  end

  @doc """
  Validates whether metrics and dimensions are compatible with each other.

  During query building we split query into two: event and session queries. However dimensions need to be
  present in both queries and hence must be compatible.

  Used during query parsing
  """
  def validate_no_metrics_dimensions_conflict(query) do
    %{event: event_only_metrics, session: session_only_metrics} =
      partition_metrics(query.metrics, query)

    %{event: event_only_dimensions, session: session_only_dimensions} =
      partition_dimensions(query.dimensions)

    conflicting_event_metrics = event_only_metrics -- @revenue_metrics

    cond do
      # event:page (optionally with event:hostname) is a special case handled in Query.Optimizer.split_sessions_query
      "event:page" in event_only_dimensions and
          event_only_dimensions -- ["event:page", "event:hostname"] == [] ->
        :ok

      not empty?(session_only_metrics) and not empty?(event_only_dimensions) ->
        {:error,
         %QueryError{
           code: :invalid_metrics,
           message:
             "Session metric(s) #{i(session_only_metrics)} cannot be queried along with event dimension(s) #{i(event_only_dimensions)}"
         }}

      not empty?(conflicting_event_metrics) and not empty?(session_only_dimensions) ->
        {:error,
         %QueryError{
           code: :invalid_metrics,
           message:
             "Event metric(s) #{i(conflicting_event_metrics)} cannot be queried along with session dimension(s) #{i(session_only_dimensions)}"
         }}

      true ->
        :ok
    end
  end

  def session_only_dimensions(query) do
    Enum.filter(query.dimensions, &(dimension_partitioner(&1) == :session))
  end

  @type table_type() :: :events | :sessions
  @type metric() :: String.t()

  @spec metric_split(list(metric()), Query.t()) :: list({table_type(), list(metric())})
  def metric_split(requested_metrics, query) do
    metrics = partition_metrics(requested_metrics, query)

    filters =
      query.filters
      |> dimensions_used_in_filters()
      |> partition_dimensions()

    dimensions = partition_dimensions(query.dimensions)

    cond do
      # Only one table needs to be queried
      empty?(metrics.event) && empty?(filters.event) && empty?(dimensions.event) ->
        [sessions: metrics.session ++ metrics.either ++ metrics.sample_percent]

      empty?(metrics.session) && empty?(filters.session) && empty?(dimensions.session) ->
        [events: metrics.event ++ metrics.either ++ metrics.sample_percent]

      # Filters and/or dimensions on both events and sessions, but only one kind of metric
      empty?(metrics.event) && empty?(dimensions.event) ->
        [sessions: metrics.session ++ metrics.either ++ metrics.sample_percent]

      empty?(metrics.session) && empty?(dimensions.session) ->
        [events: metrics.event ++ metrics.either ++ metrics.sample_percent]

      # Default: prefer events
      true ->
        [
          events: metrics.event ++ metrics.either ++ metrics.sample_percent,
          sessions: metrics.session ++ metrics.sample_percent
        ]
    end
    |> Enum.flat_map(&smear_session_metrics(&1, query))
    |> Enum.reject(fn {_table_type, metrics} -> empty?(metrics) end)
  end

  # :TRICKY: When counting session metrics, we want to count each visit/visitor across
  #   the length of the session, not just when events occurred or when session started.
  #   For this reason, we smear the session metrics across the length of the session.
  #   See `time_slots` usage in `Plausible.Stats.SQL.Expression` to understand how this is done.
  @smearable_metrics [:visitors, :visits]
  defp smear_session_metrics({:sessions, metrics} = value, query) do
    if ("time:minute" in query.dimensions or "time:hour" in query.dimensions) and
         not filtering_on_dimension?(query, "event:goal") do
      # Split metrics into two groups: one with visitors and visits, and the remaining ones
      {smearable_metrics, session_metrics} = Enum.split_with(metrics, &(&1 in @smearable_metrics))

      [
        {:sessions, session_metrics},
        {:sessions_smeared, smearable_metrics}
      ]
    else
      [value]
    end
  end

  defp smear_session_metrics(value, _query), do: [value]

  # Note: This is inaccurate when filtering but required for old backwards compatibility
  defp metric_partitioner(%Query{legacy_breakdown: true}, :pageviews), do: :either
  defp metric_partitioner(%Query{legacy_breakdown: true}, :events), do: :either

  # :TRICKY: For time:minute dimension we prefer sessions over events as there
  # might be minutes where no events occurred but the session was active.
  defp metric_partitioner(query, metric) when metric in [:visitors, :visits] do
    if "time:minute" in query.dimensions and not filtering_on_dimension?(query, "event:goal") do
      :session
    else
      :either
    end
  end

  defp metric_partitioner(_, :conversion_rate), do: :either
  defp metric_partitioner(_, :group_conversion_rate), do: :either
  defp metric_partitioner(_, :percentage), do: :either

  defp metric_partitioner(_, :average_revenue), do: :event
  defp metric_partitioner(_, :total_revenue), do: :event
  defp metric_partitioner(_, :scroll_depth), do: :event
  defp metric_partitioner(_, :pageviews), do: :event
  defp metric_partitioner(_, :events), do: :event
  defp metric_partitioner(_, :bounce_rate), do: :session
  defp metric_partitioner(_, :time_on_page), do: :event
  defp metric_partitioner(_, :visit_duration), do: :session
  defp metric_partitioner(_, :views_per_visit), do: :session
  defp metric_partitioner(_, :exit_rate), do: :session

  # Calculated metrics - handled on callsite separately from other metrics.
  defp metric_partitioner(_, :total_visitors), do: :other
  # Sample percentage is included in both tables if queried.
  defp metric_partitioner(_, :sample_percent), do: :sample_percent

  defp dimension_partitioner("event:" <> _), do: :event
  defp dimension_partitioner("visit:entry_page"), do: :session
  defp dimension_partitioner("visit:entry_page_hostname"), do: :session
  defp dimension_partitioner("visit:exit_page"), do: :session
  defp dimension_partitioner("visit:exit_page_hostname"), do: :session

  defp dimension_partitioner("visit:" <> _), do: :either

  defp dimension_partitioner(_), do: :either

  @empty_dimension_partition %{event: [], session: [], either: []}
  defp partition_dimensions(dimensions) do
    Enum.reduce(dimensions, @empty_dimension_partition, fn dimension, acc ->
      key = dimension_partitioner(dimension)
      Map.put(acc, key, Map.fetch!(acc, key) ++ [dimension])
    end)
  end

  @empty_metric_partition %{event: [], session: [], either: [], other: [], sample_percent: []}
  defp partition_metrics(metrics, query) do
    Enum.reduce(metrics, @empty_metric_partition, fn metric, acc ->
      key = metric_partitioner(query, metric)
      Map.put(acc, key, Map.fetch!(acc, key) ++ [metric])
    end)
  end

  defp i(list) when is_list(list) do
    Enum.map_join(list, ", ", &"`#{&1}`")
  end
end
