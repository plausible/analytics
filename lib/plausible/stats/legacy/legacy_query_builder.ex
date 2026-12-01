defmodule Plausible.Stats.Legacy.QueryBuilder do
  @moduledoc """
  Module used to parse URL search params to a valid Query, used to power the API for the dashboard
  and v1 of our Stats API.

  @deprecated
  """

  use Plausible

  alias Plausible.Stats.{Filters, Query, DateTimeRange}
  alias Plausible.Stats.Query.ApiParser
  alias Plausible.Times

  def from(site, params, debug_metadata, now \\ nil) do
    now = now || DateTime.utc_now(:second)

    query =
      Query
      |> struct!(
        now: now,
        debug_metadata: debug_metadata,
        site_id: site.id,
        site_native_stats_start_at: site.native_stats_start_at
      )
      |> put_input_date_range(site, params)
      |> put_timezone(site)
      |> put_dimensions(params)
      |> put_parsed_filters(params)
      |> resolve_segments(site)
      |> preload_goals_and_revenue(site)
      |> put_consolidated_site_ids(site)
      |> put_order_by(params)
      |> put_include(params)
      |> Query.Builder.put_comparison_utc_time_range()
      |> Query.put_imported_opts(site)
      |> Query.Builder.set_time_on_page_data(site)

    on_ee do
      sample_rate = Plausible.Stats.Sampling.sample_rate(Query.to_scope(query))
      query = struct!(query, sample_rate: sample_rate)
    end

    query
  end

  on_ee do
    defp put_consolidated_site_ids(query, %Plausible.Site{} = site) do
      if Plausible.Sites.consolidated?(site) do
        site_ids = Plausible.ConsolidatedView.Cache.get(site.domain)
        struct!(query, consolidated_site_ids: site_ids)
      else
        query
      end
    end
  else
    defp put_consolidated_site_ids(query, _site), do: query
  end

  defp resolve_segments(query, site) do
    with {:ok, preloaded_segments} <-
           Plausible.Segments.Filters.preload_needed_segments(site, query.filters),
         {:ok, filters} <-
           Plausible.Segments.Filters.resolve_segments(query.filters, preloaded_segments) do
      struct!(query,
        filters: filters
      )
    end
  end

  defp preload_goals_and_revenue(query, site) do
    {preloaded_goals, revenue_warning, revenue_currencies} =
      Plausible.Stats.Query.Builder.preload_goals_and_revenue(
        site,
        query.metrics,
        query.filters,
        query.dimensions
      )

    struct!(query,
      preloaded_goals: preloaded_goals,
      revenue_warning: revenue_warning,
      revenue_currencies: revenue_currencies
    )
  end

  defp put_input_date_range(%Query{now: now} = query, _site, %{"period" => period})
       when period in ["realtime", "30m"] do
    {duration_minutes, input_date_range_atom} =
      case period do
        "realtime" -> {5, :realtime}
        "30m" -> {30, :realtime_30m}
      end

    first_datetime = DateTime.shift(now, minute: -duration_minutes)
    last_datetime = DateTime.shift(now, second: 5)

    datetime_range =
      DateTimeRange.new!(first_datetime, last_datetime) |> DateTimeRange.to_timezone("Etc/UTC")

    struct!(query, input_date_range: input_date_range_atom, utc_time_range: datetime_range)
  end

  defp put_input_date_range(%Query{now: now} = query, site, %{"period" => "day"} = params) do
    date = parse_single_date(query, params)

    datetime_range =
      if Date.compare(Times.to_date(now, site.timezone), date) == :eq do
        DateTimeRange.new!(date, now, site.timezone)
      else
        DateTimeRange.new!(date, date, site.timezone)
      end
      |> DateTimeRange.to_timezone("Etc/UTC")

    struct!(query, input_date_range: :day, utc_time_range: datetime_range)
  end

  defp put_input_date_range(%Query{now: now} = query, _site, %{"period" => "24h"}) do
    from = DateTime.shift(now, hour: -24)
    datetime_range = DateTimeRange.new!(from, now)
    struct!(query, input_date_range: :"24h", utc_time_range: datetime_range)
  end

  defp put_input_date_range(query, site, %{"period" => period} = params)
       when period in ["7d", "28d", "30d", "91d"] do
    {days, "d"} = Integer.parse(period)

    end_date = parse_single_date(query, params) |> Date.shift(day: -1)
    start_date = end_date |> Date.shift(day: 1 - days)

    datetime_range =
      DateTimeRange.new!(start_date, end_date, site.timezone)
      |> DateTimeRange.to_timezone("Etc/UTC")

    struct!(query, input_date_range: {:last_n_days, days}, utc_time_range: datetime_range)
  end

  defp put_input_date_range(query, site, %{"period" => "month"} = params) do
    date = parse_single_date(query, params)
    start_date = Date.beginning_of_month(date)
    end_date = Date.end_of_month(date)

    datetime_range =
      DateTimeRange.new!(start_date, end_date, site.timezone)
      |> DateTimeRange.to_timezone("Etc/UTC")

    struct!(query, input_date_range: :month, utc_time_range: datetime_range)
  end

  defp put_input_date_range(query, site, %{"period" => "6mo"} = params) do
    end_date =
      parse_single_date(query, params)
      |> Date.shift(month: -1)
      |> Date.end_of_month()

    start_date =
      Date.shift(end_date, month: -5)
      |> Date.beginning_of_month()

    datetime_range =
      DateTimeRange.new!(start_date, end_date, site.timezone)
      |> DateTimeRange.to_timezone("Etc/UTC")

    struct!(query, input_date_range: {:last_n_months, 6}, utc_time_range: datetime_range)
  end

  defp put_input_date_range(query, site, %{"period" => "12mo"} = params) do
    end_date =
      parse_single_date(query, params)
      |> Date.shift(month: -1)
      |> Date.end_of_month()

    start_date =
      Date.shift(end_date, month: -11)
      |> Date.beginning_of_month()

    datetime_range =
      DateTimeRange.new!(start_date, end_date, site.timezone)
      |> DateTimeRange.to_timezone("Etc/UTC")

    struct!(query, input_date_range: {:last_n_months, 12}, utc_time_range: datetime_range)
  end

  defp put_input_date_range(query, site, %{"period" => "year"} = params) do
    end_date =
      parse_single_date(query, params)
      |> Plausible.Times.end_of_year()

    start_date = Plausible.Times.beginning_of_year(end_date)

    datetime_range =
      DateTimeRange.new!(start_date, end_date, site.timezone)
      |> DateTimeRange.to_timezone("Etc/UTC")

    struct!(query, input_date_range: :year, utc_time_range: datetime_range)
  end

  defp put_input_date_range(query, site, %{"period" => "all"}) do
    today = today(query)
    start_date = Plausible.Sites.ensure_stats_start_date(site).stats_start_date || today

    datetime_range =
      DateTimeRange.new!(start_date, today, site.timezone) |> DateTimeRange.to_timezone("Etc/UTC")

    struct!(query, input_date_range: :all, utc_time_range: datetime_range)
  end

  defp put_input_date_range(
         query,
         site,
         %{"period" => "custom", "from" => from, "to" => to} = params
       ) do
    new_params =
      params
      |> Map.drop(["from", "to"])
      |> Map.put("date", Enum.join([from, to], ","))

    put_input_date_range(query, site, new_params)
  end

  defp put_input_date_range(query, site, %{"period" => "custom", "date" => date}) do
    [from, to] = String.split(date, ",")
    from_date = Date.from_iso8601!(String.trim(from))
    to_date = Date.from_iso8601!(String.trim(to))

    datetime_range =
      DateTimeRange.new!(from_date, to_date, site.timezone)
      |> DateTimeRange.to_timezone("Etc/UTC")

    struct!(query, input_date_range: :custom, utc_time_range: datetime_range)
  end

  defp put_input_date_range(query, site, params) do
    put_input_date_range(query, site, Map.merge(params, %{"period" => "30d"}))
  end

  defp put_timezone(query, site) do
    struct!(query, timezone: site.timezone)
  end

  defp put_dimensions(query, params) do
    if not is_nil(params["property"]) do
      struct!(query, dimensions: [params["property"]])
    else
      struct!(query, dimensions: Map.get(params, "dimensions", []))
    end
  end

  defp put_include(query, params) do
    include = parse_include(params["include"])

    query
    |> struct!(include: include)
    |> Query.set_include(:compare, parse_include_compare(params))
    |> Query.set_include(:compare_match_day_of_week, params["match_day_of_week"] == "true")
    |> Query.set_include(:imports, params["with_imported"] == "true")
  end

  @doc """
  ### Examples:
      iex> QueryBuilder.parse_order_by(nil)
      []

      iex> QueryBuilder.parse_order_by("")
      []

      iex> QueryBuilder.parse_order_by("0")
      []

      iex> QueryBuilder.parse_order_by("[}")
      []

      iex> QueryBuilder.parse_order_by(~s({"any":"object"}))
      []

      iex> QueryBuilder.parse_order_by(~s([["visitors","invalid"]]))
      []

      iex> QueryBuilder.parse_order_by(~s([["visitors","desc"]]))
      [{:visitors, :desc}]

      iex> QueryBuilder.parse_order_by(~s([["visitors","asc"],["visit:source","desc"]]))
      [{:visitors, :asc}, {"visit:source", :desc}]
  """
  def parse_order_by(order_by) do
    with true <- is_binary(order_by),
         {:ok, order_by} <- JSON.decode(order_by),
         {:ok, order_by} <- ApiParser.parse_order_by(order_by) do
      order_by
    else
      _ -> []
    end
  end

  @doc """
  ### Examples:
      iex> Plausible.Stats.Legacy.QueryBuilder.parse_include(nil)
      Plausible.Stats.Query.ApiParser.default_include()

      iex> Plausible.Stats.Legacy.QueryBuilder.parse_include(~s({"total_rows": true}))
      Map.merge(Plausible.Stats.Query.ApiParser.default_include(), %{total_rows: true})
  """
  def parse_include(include) do
    include =
      with true <- is_binary(include),
           {:ok, include} <- JSON.decode(include),
           {:ok, include} <- ApiParser.parse_include(include) do
        include
      else
        _ -> %{}
      end

    Plausible.Stats.Query.ApiParser.default_include()
    |> Map.merge(include)
  end

  @doc """
  Parses the `filters` param of a `Query.from/3` call.

  We are in the process of moving away from `Query.from/3`, but two kinds of
  clients still use it, and they send filters in different formats:

    * Stats API v1 (aggregate, breakdown, timeseries) sends a filter expression
      string, e.g. `visit:browser==Chrome;event:page==/blog`.
    * Some dashboard endpoints (that are not migrated to API v2 yet) send
      JSON-encoded filters in the Stats API v2 format: filter suggestions,
      funnels, exploration and Google search terms.

  Returns an empty list when `filters` is `nil` or JSON that is not a list.

  ### Examples:
      iex> QueryBuilder.parse_filters("visit:browser!=Chrome")
      [[:is_not, "visit:browser", ["Chrome"]]]

      iex> QueryBuilder.parse_filters(~s([["is","visit:browser",["Chrome"]]]))
      [[:is, "visit:browser", ["Chrome"]]]

      iex> QueryBuilder.parse_filters(nil)
      []
  """
  def parse_filters(filters) when is_binary(filters) do
    case Jason.decode(filters) do
      {:ok, filters} when is_list(filters) -> parse_filters(filters)
      {:ok, _} -> []
      {:error, err} -> Filters.LegacyStatsAPIFilterParser.parse_filter_expression(err.data)
    end
  end

  def parse_filters(filters) when is_list(filters) do
    {:ok, parsed_filters} = Filters.Parser.parse(filters)
    parsed_filters
  end

  def parse_filters(_), do: []

  defp put_order_by(query, %{} = params) do
    struct!(query, order_by: parse_order_by(params["order_by"]))
  end

  defp put_parsed_filters(query, params) do
    struct!(query, filters: parse_filters(params["filters"]))
  end

  defp today(query) do
    query.now |> DateTime.to_date()
  end

  defp parse_single_date(query, params) do
    case params["date"] do
      "today" -> query.now |> DateTime.to_date()
      date when is_binary(date) -> Date.from_iso8601!(date)
      _ -> today(query)
    end
  end

  defp parse_include_compare(%{"period" => period}) when period in ~w(realtime all),
    do: nil

  defp parse_include_compare(%{"comparison" => "previous_period"}), do: :previous_period
  defp parse_include_compare(%{"comparison" => "year_over_year"}), do: :year_over_year

  # Stats API v1
  defp parse_include_compare(%{"compare" => "previous_period"}), do: :previous_period

  defp parse_include_compare(%{"comparison" => "custom"} = params) do
    from_date = Date.from_iso8601!(params["compare_from"])
    to_date = Date.from_iso8601!(params["compare_to"])
    {:date_range, from_date, to_date}
  end

  defp parse_include_compare(_options), do: nil
end
