defmodule PlausibleWeb.MCP.RateLimit do
  @moduledoc """
  Rate limits for MCP requests.

  Every authenticated MCP request spends the burst limit of the grant's
  team, before the access checks. Only `tools/call` is subject to the hourly
  limit, after the team is resolved. On EE, successful tool calls and
  billable API requests share one hourly quota.
  """

  alias Plausible.Auth.CredentialContext
  alias PlausibleWeb.Api.RateLimit, as: ApiRateLimit
  alias PlausibleWeb.MCP.{Protocol, Response}
  alias PlausibleWeb.MCP.Message.Request

  def check_burst(%CredentialContext{} = credential_context, message) do
    case ApiRateLimit.check_burst(credential_context) do
      :ok -> :ok
      {:error, reason, details} -> refuse(reason, details, message)
    end
  end

  def check_hourly(
        %CredentialContext{credential: grant, team: team},
        %Request{method: "tools/call"} = request
      ) do
    case ApiRateLimit.check_hourly(grant, team) do
      :ok -> :ok
      {:error, reason, details} -> refuse(reason, details, request)
    end
  end

  def check_hourly(_credential_context, _request_or_notification), do: :ok

  # A tool error lets the model tell the user why the call failed.
  defp refuse(reason, details, %Request{method: "tools/call", id: id}) do
    Plausible.OpenTelemetry.add_error_attribute(reason)

    {:error,
     Protocol.success_response(id, %{
       content: [Protocol.text_content(message(reason, details))],
       isError: true
     })}
  end

  defp refuse(:rate_limit_burst, _details, _request_or_notification) do
    Plausible.OpenTelemetry.add_error_attribute(:rate_limit_burst)
    {:error, %Response{status: 429, body: %{error: "too_many_requests"}}}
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
