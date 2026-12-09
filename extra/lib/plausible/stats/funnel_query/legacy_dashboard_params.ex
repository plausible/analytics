defmodule Plausible.Stats.FunnelQuery.LegacyDashboardParams do
  @moduledoc """
  A temporary module to throw away later when the dashboard's funnel
  queries move from `GET /api/stats/:domain/funnels/:id` to a new,
  `POST /api/stats/:domain/query-funnel` endpoint.
  """

  @doc """
  Translates the legacy dashboard params into the shape that
  `FunnelQuery.DashboardParser` accepts.
  """
  def translate(params) do
    period = period(params["period"])

    %{
      "funnel_id" => funnel_id(params["id"]),
      "date_range" => date_range(period, params),
      "relative_date" => relative_date(params["date"]),
      "filters" => filters(params["filters"]),
      "include" => %{
        "compare" => compare(period, params),
        "compare_match_day_of_week" => params["match_day_of_week"] == "true"
      }
    }
  end

  defp funnel_id(id) do
    case Integer.parse(id) do
      {funnel_id, ""} -> funnel_id
      _ -> id
    end
  end

  @periods ~w(day 24h 7d 28d 30d 91d month 6mo 12mo year all custom realtime)

  defp period(period) when period in @periods, do: period
  defp period(_period), do: "30d"

  defp date_range("custom", params), do: [params["from"], params["to"]]
  defp date_range(period, _params), do: period

  defp relative_date("today"), do: nil
  defp relative_date(date), do: date

  defp filters(nil), do: []

  defp filters(filters) do
    case Jason.decode(filters) do
      {:ok, filters} -> filters
      {:error, _} -> filters
    end
  end

  defp compare(period, _params) when period in ["realtime", "all"], do: nil

  defp compare(_period, %{"comparison" => comparison})
       when comparison in ["previous_period", "year_over_year"],
       do: comparison

  defp compare(_period, %{"comparison" => "custom"} = params),
    do: [params["compare_from"], params["compare_to"]]

  defp compare(_period, _params), do: nil
end
