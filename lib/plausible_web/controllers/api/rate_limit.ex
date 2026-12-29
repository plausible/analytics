defmodule PlausibleWeb.Api.RateLimit do
  @moduledoc """
  Rate limits are imposed on API callers to prevent overloading the server and
  enforce team quotas.
  """

  use Plausible

  alias Plausible.Auth.ApiKey
  alias Plausible.OAuth.Grant
  alias Plausible.Teams.Team

  @typep credential :: ApiKey.t() | Grant.t()
  @typep hourly_details :: %{limit: non_neg_integer(), resets_at: DateTime.t()}
  @typep burst_details :: %{limit: pos_integer(), within_seconds: pos_integer()}

  defp counter_key(_credential, %Team{identifier: identifier}),
    do: "api_request:team:#{identifier}"

  defp counter_key(%ApiKey{user_id: user_id}, nil), do: "api_request:legacy_user:#{user_id}"

  @doc """
  Checks if the caller's team is within its hourly API quota, then within its
  burst limit.

  On EE, the hourly limit counts the team's billable requests in the current
  UTC hour. On site-scoped endpoints, a legacy API key uses the site's team
  budget. If no team resolves, all legacy keys from the same user share a
  counter on each node. That counter counts every request that passes this
  check, billable or not.

  The hourly limit does not apply to Community Edition.
  """
  @spec check_burst_and_hourly(credential(), Team.t() | nil) ::
          :ok
          | {:error, :rate_limit_hourly, hourly_details()}
          | {:error, :rate_limit_burst, burst_details()}
  def check_burst_and_hourly(credential, resolved_team) do
    with :ok <- check_hourly(credential, resolved_team) do
      check_burst(credential, resolved_team)
    end
  end

  on_ee do
    alias Plausible.ApiRequestLog.HourlyUsage
    alias Plausible.Teams.Billing
    alias Plausible.Times

    defp check_hourly(credential, %Team{} = team) do
      limit =
        case credential do
          %ApiKey{} -> team.hourly_api_request_limit
          %Grant{} -> Billing.mcp_hourly_request_limit(team)
        end

      now = DateTime.utc_now(:second)

      if limit <= 0 do
        hourly_denial(limit, now)
      else
        case HourlyUsage.count(team.id, now) do
          :unavailable -> :ok
          count when count < limit -> :ok
          _count -> hourly_denial(limit, now)
        end
      end
    end

    defp check_hourly(%ApiKey{team_id: nil} = legacy_key, nil) do
      limit =
        Application.fetch_env!(:plausible, __MODULE__)
        |> Keyword.fetch!(:legacy_per_user_hourly_request_limit)

      key = counter_key(legacy_key, nil)

      case Plausible.RateLimit.check_rate(key, to_timeout(hour: 1), limit) do
        {:allow, _} -> :ok
        {:deny, _} -> hourly_denial(limit, DateTime.utc_now(:second))
      end
    end

    defp hourly_denial(limit, now) do
      resets_at = now |> Times.beginning_of_hour() |> DateTime.add(1, :hour)
      {:error, :rate_limit_hourly, %{limit: limit, resets_at: resets_at}}
    end
  else
    defp check_hourly(_credential, _resolved_team) do
      if always(true),
        do: :ok,
        else: {:error, :rate_limit_hourly, %{limit: 0, resets_at: DateTime.utc_now(:second)}}
    end
  end

  @doc """
  Checks if the caller's team is within its burst limit. This limit prevents
  overloading Plausible servers.

  All API requests, billable or not, count towards this limit.
  """
  @spec check_burst(credential(), Team.t() | nil) ::
          :ok | {:error, :rate_limit_burst, burst_details()}
  def check_burst(credential, resolved_team) do
    config = Application.fetch_env!(:plausible, __MODULE__)
    limit = Keyword.fetch!(config, :burst_request_limit)
    within_seconds = Keyword.fetch!(config, :burst_period_seconds)
    key = counter_key(credential, resolved_team)

    case Plausible.RateLimit.check_rate(key, to_timeout(second: within_seconds), limit) do
      {:allow, _} -> :ok
      {:deny, _} -> {:error, :rate_limit_burst, %{limit: limit, within_seconds: within_seconds}}
    end
  end
end
