defmodule PlausibleWeb.MCP.RateLimit do
  @moduledoc """
  Rate limits for MCP requests.

  Every authenticated MCP request spends the team's burst limit. Only
  `tools/call` is subject to the hourly limit. On EE, successful tool calls
  and billable API requests share one hourly quota.
  """

  alias Plausible.Auth.CredentialContext
  alias PlausibleWeb.Api.RateLimit, as: ApiRateLimit
  alias PlausibleWeb.MCP.{Protocol, Response}
  alias PlausibleWeb.MCP.Message.Request

  # A tool error lets the model tell the user why the call failed.
  def check(%CredentialContext{credential: grant, team: team}, %Request{
        method: "tools/call",
        id: id
      }) do
    case ApiRateLimit.check_burst_and_hourly(grant, team) do
      :ok ->
        :ok

      {:error, reason, details} ->
        Plausible.OpenTelemetry.add_error_attribute(reason)

        {:error,
         Protocol.success_response(id, %{
           content: [Protocol.text_content(message(reason, details))],
           isError: true
         })}
    end
  end

  def check(%CredentialContext{credential: grant, team: team}, _request_or_notification) do
    case ApiRateLimit.check_burst(grant, team) do
      :ok ->
        :ok

      {:error, :rate_limit_burst, _details} ->
        Plausible.OpenTelemetry.add_error_attribute(:rate_limit_burst)
        {:error, %Response{status: 429, body: %{error: "too_many_requests"}}}
    end
  end

  defp message(:rate_limit_hourly, %{limit: limit, resets_at: resets_at}) do
    "Your team reached its hourly request limit (#{limit} per hour). " <>
      "The limit resets in #{time_until(resets_at)}."
  end

  defp message(:rate_limit_burst, %{limit: limit, within_seconds: within_seconds}) do
    "Too many requests in a short time. The limit is #{limit} " <>
      "per #{within_seconds} seconds. Try again in a few seconds."
  end

  defp time_until(resets_at) do
    seconds = DateTime.diff(resets_at, DateTime.utc_now(:second))

    case max(1, ceil(seconds / 60)) do
      1 -> "1 minute"
      minutes -> "#{minutes} minutes"
    end
  end
end
