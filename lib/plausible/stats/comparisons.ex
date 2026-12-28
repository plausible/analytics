defmodule Plausible.Stats.Comparisons do
  @moduledoc """
  This module provides functions for comparing query periods.

  It allows you to compare a given period with a previous period or with the
  same period from the previous year. For example, you can compare this month's
  main graph with last month or with the same month from last year.
  """

  use Plausible

  alias Plausible.Stats
  alias Plausible.Stats.{DateTimeRange, Query, QueryCore, QueryError, QueryPeriod, Time}
  alias Plausible.Times

  @type compare_mode() ::
          :previous_period
          | :year_over_year
          | {:date_range, Date.t(), Date.t()}
          | {:datetime_range, DateTime.t(), DateTime.t()}

  @compare_shorthands %{
    "previous_period" => :previous_period,
    "year_over_year" => :year_over_year
  }

  @compare_shorthand_keys Map.keys(@compare_shorthands)

  @doc false
  def parse_compare(compare) when compare in @compare_shorthand_keys do
    {:ok, @compare_shorthands[compare]}
  end

  def parse_compare([from, to] = compare) when is_binary(from) and is_binary(to) do
    case QueryPeriod.parse_date_strings(from, to) do
      {:ok, compare} -> {:ok, compare}
      {:error, _} -> {:error, invalid_compare_error(compare)}
    end
  end

  def parse_compare(nil), do: {:ok, nil}

  def parse_compare(compare), do: {:error, invalid_compare_error(compare)}

  @doc false
  def parse_compare_match_day_of_week(value), do: value == true

  defp invalid_compare_error(compare) do
    %QueryError{code: :invalid_include, message: "Invalid include.compare '#{inspect(compare)}'"}
  end

  @spec get_comparison_utc_time_range(Stats.Query.t()) :: DateTimeRange.t()
  @doc """
  Same as `get_comparison_utc_time_range/3`, with the compare options from
  `query.include`.
  """
  def get_comparison_utc_time_range(%Stats.Query{} = query) do
    get_comparison_utc_time_range(
      Query.to_core(query),
      query.include.compare,
      query.include.compare_match_day_of_week
    )
  end

  @spec get_comparison_utc_time_range(QueryCore.t(), compare_mode(), boolean()) ::
          DateTimeRange.t()
  @doc """
  Generates a `DateTimeRange` representing the comparison period of a given
  `%QueryCore{}` struct.

  Currently only historical periods are supported for comparisons (not `realtime`
  and `30m` periods).

  ## `compare_mode`

    * `:previous_period` - shifts back the query by the same number of days the
        source query has.

    * `:year_over_year` - shifts back the query by 1 year.

    * `{:date_range, from, to}` - compares the query using a custom date range.

    * `{:datetime_range, from, to}` - compares the query using a custom datetime
        range, as it is.

  ## `match_day_of_week`

    Determines whether the comparison query should be adjusted to match the
    day of the week of the source query. When this option is set to true, the
    comparison query is shifted to start on the same day of the week as the
    source query, rather than on the exact same date.

    Example: if the source query starts on Sunday, January 1st, 2023 and the
    `year_over_year` comparison query is configured to `match_day_of_week`, it
    will be shifted to start on Sunday, January 2nd, 2022 instead of January 1st.

    Note: this option has no effect in the custom date or datetime modes.

  """
  def get_comparison_utc_time_range(%QueryCore{} = query_core, compare_mode, match_day_of_week) do
    datetime_range =
      case compare_mode do
        {:datetime_range, from, to} ->
          DateTimeRange.new!(from, to)

        _ ->
          # For 24h period and today, work directly with datetime ranges to preserve time precision
          if use_datetime_for_comparison?(query_core) do
            get_comparison_datetime_range(query_core, compare_mode, match_day_of_week)
          else
            comparison_date_range =
              get_comparison_date_range(query_core, compare_mode, match_day_of_week)

            DateTimeRange.new!(
              comparison_date_range.first,
              comparison_date_range.last,
              query_core.timezone
            )
          end
      end

    DateTimeRange.to_timezone(datetime_range, "Etc/UTC")
  end

  defp use_datetime_for_comparison?(query_core) do
    if query_core.input_date_range == :day do
      today_from_now = Times.to_date(query_core.now, query_core.timezone)
      day_from_range = Times.to_date(query_core.utc_time_range.first, query_core.timezone)

      Date.compare(today_from_now, day_from_range) == :eq
    else
      query_core.input_date_range == :"24h"
    end
  end

  def get_comparison_query(
        %Query{comparison_utc_time_range: %DateTimeRange{} = comparison_range} = source_query
      ) do
    source_query
    |> Query.set(utc_time_range: comparison_range)
  end

  on_ee do
    def get_comparison_query(
          %Plausible.Stats.FunnelQuery{
            comparison_utc_time_range: %DateTimeRange{} = comparison_range
          } = source_query
        ) do
      %{source_query | utc_time_range: comparison_range}
    end
  end

  @doc """
  Builds comparison query that specifically filters for values appearing in the main query results.

  When querying for comparisons with dimensions and pagination, extra
  filters are added to ensure comparison query returns same set of results
  as main query.
  """
  def add_comparison_filters(comparison_query, main_results_list) do
    comparison_filters =
      Enum.flat_map(main_results_list, &build_comparison_filter(&1, comparison_query))

    comparison_query
    |> add_query_filters(comparison_filters)
  end

  defp add_query_filters(query, []), do: query

  defp add_query_filters(query, [filter]) do
    query
    |> Query.add_filter([:ignore_in_totals_query, filter])
    |> Query.set(pagination: nil)
  end

  defp add_query_filters(query, filters) do
    query
    |> Query.add_filter([:ignore_in_totals_query, [:or, filters]])
    |> Query.set(pagination: nil)
  end

  defp build_comparison_filter(%{dimensions: dimension_labels}, query) do
    query_filters =
      query.dimensions
      |> Enum.zip(dimension_labels)
      |> Enum.reject(fn {dimension, _label} -> Time.time_dimension?(dimension) end)
      |> Enum.map(fn {dimension, label} -> [:is, dimension, [label]] end)

    case query_filters do
      [] -> []
      [filter] -> [filter]
      filters -> [[:and, filters]]
    end
  end

  # For 24h and today periods, shift the datetime range directly to preserve time precision
  defp get_comparison_datetime_range(
         %QueryCore{input_date_range: input_range} = query_core,
         :previous_period,
         match_day_of_week
       )
       when input_range in [:"24h", :day] do
    offset =
      if match_day_of_week do
        [day: -7]
      else
        [hour: -24]
      end

    comparison_start = DateTime.shift(query_core.utc_time_range.first, offset)
    comparison_end = DateTime.shift(query_core.utc_time_range.last, offset)

    DateTimeRange.new!(comparison_start, comparison_end)
  end

  defp get_comparison_datetime_range(
         %QueryCore{input_date_range: input_range} = query_core,
         :year_over_year,
         match_day_of_week
       )
       when input_range in [:"24h", :day] do
    comparison_start = DateTime.shift(query_core.utc_time_range.first, year: -1)
    comparison_end = DateTime.shift(query_core.utc_time_range.last, year: -1)

    if match_day_of_week do
      source_first_date = Times.to_date(query_core.utc_time_range.first, query_core.timezone)
      comparison_first_date = Times.to_date(comparison_start, query_core.timezone)

      day_to_match = Date.day_of_week(source_first_date)
      matched_date = shift_to_nearest(day_to_match, comparison_first_date, source_first_date)
      days_shifted = Date.diff(matched_date, comparison_first_date)

      DateTimeRange.new!(
        DateTime.shift(comparison_start, day: days_shifted),
        DateTime.shift(comparison_end, day: days_shifted)
      )
    else
      DateTimeRange.new!(comparison_start, comparison_end)
    end
  end

  defp get_comparison_datetime_range(
         %QueryCore{input_date_range: input_range} = query_core,
         {:date_range, from_date, to_date},
         _match_day_of_week
       )
       when input_range in [:"24h", :day] do
    DateTimeRange.new!(from_date, to_date, query_core.timezone)
  end

  defp get_comparison_date_range(query_core, :year_over_year, match_day_of_week) do
    source_date_range = QueryCore.date_range(query_core, trim_trailing: true)

    start_date = source_date_range.first |> Date.shift(year: -1)
    diff_in_days = Date.diff(source_date_range.last, source_date_range.first)
    end_date = Date.add(start_date, diff_in_days)

    Date.range(start_date, end_date)
    |> maybe_match_day_of_week(source_date_range, match_day_of_week)
  end

  defp get_comparison_date_range(query_core, :previous_period, match_day_of_week) do
    source_date_range = QueryCore.date_range(query_core, trim_trailing: true)

    last = source_date_range.last
    diff_in_days = Date.diff(source_date_range.first, last) - 1

    new_first = Date.add(source_date_range.first, diff_in_days)
    new_last = Date.add(last, diff_in_days)

    Date.range(new_first, new_last)
    |> maybe_match_day_of_week(source_date_range, match_day_of_week)
  end

  defp get_comparison_date_range(
         _query_core,
         {:date_range, from_date, to_date},
         _match_day_of_week
       ) do
    Date.range(from_date, to_date)
  end

  defp maybe_match_day_of_week(comparison_date_range, source_date_range, match_day_of_week) do
    if match_day_of_week do
      day_to_match = Date.day_of_week(source_date_range.first)

      new_first =
        shift_to_nearest(
          day_to_match,
          comparison_date_range.first,
          source_date_range.first
        )

      days_shifted = Date.diff(new_first, comparison_date_range.first)
      new_last = Date.add(comparison_date_range.last, days_shifted)

      Date.range(new_first, new_last)
    else
      comparison_date_range
    end
  end

  defp shift_to_nearest(day_of_week, date, reject) do
    if Date.day_of_week(date) == day_of_week do
      date
    else
      [next_occurring(day_of_week, date), previous_occurring(day_of_week, date)]
      |> Enum.sort_by(&abs(Date.diff(date, &1)))
      |> Enum.reject(&(&1 == reject))
      |> List.first()
    end
  end

  defp next_occurring(day_of_week, date) do
    days_to_add = day_of_week - Date.day_of_week(date)
    days_to_add = if days_to_add > 0, do: days_to_add, else: days_to_add + 7

    Date.add(date, days_to_add)
  end

  defp previous_occurring(day_of_week, date) do
    days_to_subtract = Date.day_of_week(date) - day_of_week
    days_to_subtract = if days_to_subtract > 0, do: days_to_subtract, else: days_to_subtract + 7

    Date.add(date, -days_to_subtract)
  end
end
