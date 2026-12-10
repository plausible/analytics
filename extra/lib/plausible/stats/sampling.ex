defmodule Plausible.Stats.Sampling do
  @moduledoc """
  This module contains the logic to calculate the sample fraction to use for a particular query.

  To do so, it
  1) estimates how much traffic the site has per day
  2) how many days of traffic does the query cover
  3) calculates the fraction so as not to scan more than 10M events

  ### Example calculation
  traffic = 3M / day
  query covers = 14 days
  events in query = 3M / day * 14 days = 42M

  10M = 42M * fraction
  ->
  fraction = 10M / 42M
  fraction = 0.24
  """

  @default_sample_threshold 10_000_000

  import Ecto.Query

  alias Plausible.Stats.{QueryCore, SamplingCache}

  def default_sample_threshold(), do: @default_sample_threshold

  @spec add_query_hint(Ecto.Query.t(), QueryCore.t()) :: Ecto.Query.t()
  def add_query_hint(%Ecto.Query{} = q, %QueryCore{} = query_core) do
    case query_core.sample_rate do
      nil -> q
      sample_rate -> add_query_hint(q, sample_rate)
    end
  end

  @spec add_query_hint(Ecto.Query.t(), pos_integer() | float()) :: Ecto.Query.t()
  def add_query_hint(%Ecto.Query{} = query, threshold) when is_number(threshold) do
    from(x in query, hints: unsafe_fragment(^"SAMPLE #{threshold}"))
  end

  @spec add_query_hint(Ecto.Query.t()) :: Ecto.Query.t()
  def add_query_hint(%Ecto.Query{} = query) do
    add_query_hint(query, @default_sample_threshold)
  end

  @spec sample_rate(QueryCore.t()) :: float() | nil
  def sample_rate(%QueryCore{} = query_core) do
    query_core.site_ids
    |> SamplingCache.consolidated_get()
    |> fractional_sample_rate(query_core)
  end

  def fractional_sample_rate(nil = _traffic_30_day, _scope),
    do: nil

  def fractional_sample_rate(traffic_30_day, %QueryCore{} = query_core) do
    duration = queried_duration_days(query_core)

    estimated_traffic = estimate_traffic(traffic_30_day, duration, query_core)

    fraction =
      if(estimated_traffic > 0,
        do: Float.round(@default_sample_threshold / estimated_traffic, 2),
        else: 1.0
      )

    cond do
      # Don't sample small time ranges
      duration < 1 -> nil
      # If sampling doesn't have a significant effect, don't sample
      fraction > 0.4 -> nil
      true -> max(fraction, min_sample_rate())
    end
  end

  @doc """
  Number of days of stats the query's range covers, clamped to the site's native stats
  begin date (traffic before that isn't queried, so it shouldn't figure in the
  traffic estimation).
  """
  def queried_duration_days(%QueryCore{} = query_core) do
    {first, last} =
      Plausible.Stats.Time.utc_boundaries(
        query_core.utc_time_range,
        query_core.site_native_stats_start_at
      )

    days_in_range(first, last)
  end

  defp min_sample_rate(), do: 0.013

  defp estimate_traffic(traffic_30_day, duration, %QueryCore{} = query_core) do
    daily_traffic =
      traffic_30_day /
        days_of_traffic_in_30d_window(query_core.now, query_core.site_native_stats_start_at)

    estimate_by_filters(daily_traffic * duration, query_core.filters)
  end

  defp days_of_traffic_in_30d_window(now, native_stats_start_at) do
    days_from_stats_start = days_in_range(native_stats_start_at, DateTime.to_naive(now))

    cond do
      days_from_stats_start <= 1 -> 1
      days_from_stats_start <= 30 -> days_from_stats_start
      true -> 30
    end
  end

  @seconds_per_day 86_400
  # Whole days spanned by the inclusive range [first, last]. Rounds the real
  # elapsed time so a range ending at 23:59:59 counts its final day in full,
  # rather than diffing the date parts (which undercounts by one).
  defp days_in_range(first, last) do
    round(NaiveDateTime.diff(last, first, :second) / @seconds_per_day)
  end

  @filter_traffic_multiplier 1 / 4.0
  @max_filters 2

  defp estimate_by_filters(estimation, filters),
    do: estimation * @filter_traffic_multiplier ** min(length(filters), @max_filters)
end
