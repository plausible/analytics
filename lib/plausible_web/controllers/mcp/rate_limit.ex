defmodule PlausibleWeb.MCP.RateLimit do
  @moduledoc """
  Rate limits for MCP requests.

  Every authenticated MCP request spends the team's burst limit. Only
  `tools/call` spends the hourly limit, including calls that are refused
  later, like the Stats API. MCP requests and Stats API requests share
  one budget.
  """

  alias PlausibleWeb.Api.RateLimit, as: ApiRateLimit
  alias PlausibleWeb.MCP.Protocol
  alias PlausibleWeb.MCP.Message.Request

  # A tool error lets the model tell the user why the call failed.
  def check(conn, %Request{method: "tools/call", id: id}) do
    team = conn.assigns.current_team
    hourly_limit = Plausible.Teams.Billing.mcp_hourly_request_limit(team)

    case ApiRateLimit.check_burst_and_hourly(ApiRateLimit.limit_key(team), hourly_limit) do
      :ok ->
        {:ok, conn}

      {:error, reason} ->
        Plausible.OpenTelemetry.add_error_attribute(reason)

        {:error,
         Protocol.success_response(conn, id, %{
           content: [Protocol.text_content(message(reason, hourly_limit))],
           isError: true
         })}
    end
  end

  def check(conn, _request_or_notification) do
    case ApiRateLimit.check_burst(ApiRateLimit.limit_key(conn.assigns.current_team)) do
      :ok ->
        {:ok, conn}

      {:error, :rate_limit_burst} ->
        Plausible.OpenTelemetry.add_error_attribute(:rate_limit_burst)
        {:error, Protocol.json_resp(conn, 429, %{error: "too_many_requests"})}
    end
  end

  defp message(:rate_limit_hourly, hourly_limit) do
    "Your team reached its hourly request limit (#{hourly_limit} per hour). " <>
      "The limit resets in #{minutes_to_next_full_hour()}."
  end

  defp message(:rate_limit_burst, _hourly_limit) do
    "Too many requests in a short time. The limit is #{ApiRateLimit.burst_request_limit()} " <>
      "per #{ApiRateLimit.burst_period_seconds()} seconds. Try again in a few seconds."
  end

  defp minutes_to_next_full_hour() do
    case 60 - DateTime.utc_now().minute do
      1 -> "1 minute"
      minutes -> "#{minutes} minutes"
    end
  end
end
