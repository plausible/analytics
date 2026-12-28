defmodule PlausibleWeb.Api.RateLimitTest do
  use ExUnit.Case, async: false
  use Plausible.TestUtils

  alias Plausible.ApiRequestLog.HourlyUsage
  alias Plausible.Auth.ApiKey
  alias Plausible.Teams.Team
  alias PlausibleWeb.Api.RateLimit

  # Rate limits are enforced in fixed time windows, so a reset might happen
  # during a test. A test that expects a refusal makes 2 * limit + 1 requests.
  # Then at least one request is refused, even if the counter resets.

  describe "check_burst/2" do
    test "refuses a request over the burst limit" do
      patch_env(RateLimit,
        legacy_per_user_hourly_request_limit: 600,
        burst_request_limit: 1,
        burst_period_seconds: 10
      )

      team = %Team{identifier: "rate-limit-test-#{System.unique_integer([:positive])}"}
      api_key = %ApiKey{team: team}

      check_results = for _ <- 1..3, do: RateLimit.check_burst(api_key, team)

      assert :ok in check_results

      assert {:error, :rate_limit_burst, %{limit: 1, within_seconds: 10}} in check_results
    end
  end

  describe "check_burst_and_hourly/2" do
    @tag :ee_only
    test "refuses a zero hourly limit when hourly usage is unavailable" do
      :ok = Supervisor.terminate_child(Plausible.Supervisor, HourlyUsage)

      on_exit(fn ->
        assert {:ok, _pid} = Supervisor.restart_child(Plausible.Supervisor, HourlyUsage)
      end)

      team = %Team{id: System.unique_integer([:positive]), hourly_api_request_limit: 0}
      api_key = %ApiKey{team: team}

      assert {:error, :rate_limit_hourly, %{limit: 0}} =
               RateLimit.check_burst_and_hourly(api_key, team)
    end

    @tag :ee_only
    test "an hourly denial includes the limit and the reset time" do
      patch_env(RateLimit, legacy_per_user_hourly_request_limit: 0)
      api_key = %ApiKey{user_id: System.unique_integer([:positive])}

      assert {:error, :rate_limit_hourly, %{limit: 0, resets_at: %DateTime{} = resets_at}} =
               RateLimit.check_burst_and_hourly(api_key, nil)

      assert resets_at.minute == 0
      assert resets_at.second == 0
    end
  end
end
