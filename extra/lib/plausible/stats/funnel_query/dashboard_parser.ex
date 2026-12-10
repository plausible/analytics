defmodule Plausible.Stats.FunnelQuery.DashboardParser do
  @moduledoc """
  Parses the params of a dashboard funnel query into `%FunnelQuery.ParsedParams{}`.
  """

  alias Plausible.Stats.{Comparisons, Filters, QueryError, QueryPeriod}
  alias Plausible.Stats.FunnelQuery.{Include, ParsedParams}

  def parse(params, opts \\ []) do
    with {:ok, funnel_id} <- parse_funnel_id(params["funnel_id"]),
         {:ok, input_date_range} <-
           QueryPeriod.parse_dashboard_input_date_range(params["date_range"]),
         {:ok, relative_date} <- QueryPeriod.parse_relative_date(params["relative_date"]),
         {:ok, filters} <- Filters.Parser.parse(params["filters"]),
         {:ok, include} <- parse_include(params) do
      {:ok,
       %ParsedParams{
         funnel_id: funnel_id,
         input_date_range: input_date_range,
         relative_date: relative_date,
         filters: filters,
         include: include,
         now: Keyword.get(opts, :now)
       }}
    end
  end

  defp parse_include(params) do
    with {:ok, compare} <- Comparisons.parse_compare(params["include"]["compare"]) do
      {:ok,
       %Include{
         compare: compare,
         compare_match_day_of_week:
           Comparisons.parse_compare_match_day_of_week(
             params["include"]["compare_match_day_of_week"]
           )
       }}
    end
  end

  defp parse_funnel_id(funnel_id) when is_integer(funnel_id), do: {:ok, funnel_id}

  defp parse_funnel_id(funnel_id) do
    {:error,
     %QueryError{code: :invalid_funnel_id, message: "Invalid funnel_id #{inspect(funnel_id)}"}}
  end
end
