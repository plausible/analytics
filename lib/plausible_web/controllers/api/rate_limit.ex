defmodule PlausibleWeb.Api.RateLimit do
  @moduledoc """
  Rate limits are imposed on API callers to prevent overloading the server and
  enforce team quotas.
  """

  use Plausible

  alias Plausible.Auth.{ApiKey, CredentialContext}
  alias Plausible.OAuth.Grant
  alias Plausible.Teams.Team

  @typep credential :: ApiKey.t() | Grant.t()
  @typep hourly_details :: %{limit: non_neg_integer(), resets_at: DateTime.t()}
  @typep burst_details :: %{limit: pos_integer(), within_seconds: pos_integer()}

  defp counter_key(_credential, %Team{id: id}), do: team_counter_key(id)

  defp counter_key(%ApiKey{user_id: user_id}, nil), do: "api_request:legacy_user:#{user_id}"

  defp team_counter_key(team_id), do: "api_request:team:#{team_id}"

  @doc """
  Checks if the caller's team is within its hourly API quota, then within its
  burst limit. See `check_hourly/2` and `check_burst/2`.

  On site-scoped endpoints, a legacy API key uses the site's team budget for
  both limits.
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

  @doc """
  Checks if the caller's team is within its hourly API quota.

  On EE, the hourly limit counts the team's billable requests in the current
  UTC hour. Without a team, all legacy keys from the same user share a
  counter on each node. That counter counts every request that passes this
  check, billable or not.

  The hourly limit does not apply to Community Edition.
  """
  @spec check_hourly(credential(), Team.t() | nil) ::
          :ok | {:error, :rate_limit_hourly, hourly_details()}
  def check_hourly(credential, resolved_team)

  on_ee do
    alias Plausible.ApiRequestLog.HourlyUsage
    alias Plausible.Teams.Billing
    alias Plausible.Times

    def check_hourly(credential, %Team{} = team) do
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

    def check_hourly(%ApiKey{team_id: nil} = legacy_key, nil) do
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
    def check_hourly(_credential, _resolved_team) do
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
    credential
    |> counter_key(resolved_team)
    |> check_burst_by_key()
  end

  @doc """
  Checks the burst limit right after authentication, before the team and
  site are resolved. A credential bound to a team spends that team's
  counter. A legacy API key spends its user's counter.
  """
  @spec check_burst(CredentialContext.t()) :: :ok | {:error, :rate_limit_burst, burst_details()}
  def check_burst(%CredentialContext{credential_team_id: nil, credential: credential}),
    do: credential |> counter_key(nil) |> check_burst_by_key()

  def check_burst(%CredentialContext{credential_team_id: team_id}),
    do: team_id |> team_counter_key() |> check_burst_by_key()

  defp check_burst_by_key(key) do
    config = Application.fetch_env!(:plausible, __MODULE__)
    limit = Keyword.fetch!(config, :burst_request_limit)
    within_seconds = Keyword.fetch!(config, :burst_period_seconds)

    case Plausible.RateLimit.check_rate(key, to_timeout(second: within_seconds), limit) do
      {:allow, _} -> :ok
      {:deny, _} -> {:error, :rate_limit_burst, %{limit: limit, within_seconds: within_seconds}}
    end
  end
end
