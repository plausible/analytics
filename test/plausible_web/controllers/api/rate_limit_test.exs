defmodule PlausibleWeb.Api.RateLimitTest do
  use ExUnit.Case, async: false
  use Plausible.TestUtils

  alias Plausible.ApiRequestLog.HourlyUsage
  alias Plausible.Auth.{ApiKey, CredentialContext, User}
  alias Plausible.OAuth.Grant
  alias Plausible.Teams.Team
  alias PlausibleWeb.Api.RateLimit

  # Rate limits are enforced in fixed time windows, so a reset might happen
  # during a test. A test that expects a refusal makes 2 * limit + 1 requests.
  # Then at least one request is refused, even if the counter resets.

  describe "check_burst/2" do
    test "refuses a request over the burst limit" do
      burst_limit(1)
      team = %Team{id: unique_id()}
      api_key = %ApiKey{team: team}

      check_results = for _ <- 1..3, do: RateLimit.check_burst(api_key, team)

      assert :ok in check_results

      assert {:error, :rate_limit_burst, %{limit: 1, within_seconds: 10}} in check_results
    end
  end

  describe "check_burst/1" do
    setup do
      burst_limit(1)
    end

    test "refuses a request over the burst limit" do
      credential_context = team_key_context(unique_id())

      check_results = for _ <- 1..3, do: RateLimit.check_burst(credential_context)

      assert :ok in check_results

      assert {:error, :rate_limit_burst, %{limit: 1, within_seconds: 10}} in check_results
    end

    test "a team API key spends the counter of its team" do
      assert shares_counter?(
               &RateLimit.check_burst(team_key_context(&1)),
               &RateLimit.check_burst(%ApiKey{}, %Team{id: &1})
             )
    end

    test "an OAuth grant spends the counter of its team" do
      assert shares_counter?(
               &RateLimit.check_burst(grant_context(&1)),
               &RateLimit.check_burst(%Grant{}, %Team{id: &1})
             )
    end

    test "a legacy API key spends the counter of its user" do
      assert shares_counter?(
               &RateLimit.check_burst(legacy_key_context(&1)),
               &RateLimit.check_burst(%ApiKey{user_id: &1, team_id: nil}, nil)
             )
    end

    test "a legacy API key does not spend the counter of a team" do
      refute shares_counter?(
               &RateLimit.check_burst(legacy_key_context(&1)),
               &RateLimit.check_burst(%ApiKey{}, %Team{id: &1})
             )
    end
  end

  describe "check_hourly/2" do
    @tag :ee_only
    test "refuses a zero hourly limit when hourly usage is unavailable" do
      :ok = Supervisor.terminate_child(Plausible.Supervisor, HourlyUsage)

      on_exit(fn ->
        assert {:ok, _pid} = Supervisor.restart_child(Plausible.Supervisor, HourlyUsage)
      end)

      team = %Team{id: unique_id(), hourly_api_request_limit: 0}
      api_key = %ApiKey{team: team}

      assert {:error, :rate_limit_hourly, %{limit: 0}} = RateLimit.check_hourly(api_key, team)
    end

    @tag :ee_only
    test "an hourly denial includes the limit and the reset time" do
      patch_env(RateLimit, legacy_per_user_hourly_request_limit: 0)
      api_key = %ApiKey{user_id: unique_id()}

      assert {:error, :rate_limit_hourly, %{limit: 0, resets_at: %DateTime{} = resets_at}} =
               RateLimit.check_hourly(api_key, nil)

      assert resets_at.minute == 0
      assert resets_at.second == 0
    end
  end

  defp burst_limit(limit) do
    patch_env(RateLimit,
      legacy_per_user_hourly_request_limit: 600,
      burst_request_limit: limit,
      burst_period_seconds: 10
    )
  end

  # With a burst limit of 1, a second check on the same counter is refused,
  # unless the window resets between the two checks. The window resets at
  # most once during the test, so of three tries with fresh IDs, at least two
  # are refused when the counter is shared, and none when it is not.
  defp shares_counter?(first_check, second_check) do
    refusals =
      Enum.count(1..3, fn _ ->
        id = unique_id()
        :ok = first_check.(id)
        second_check.(id) != :ok
      end)

    refusals >= 2
  end

  defp team_key_context(team_id) do
    CredentialContext.new(%ApiKey{team_id: team_id}, %User{}, [], team_id)
  end

  defp grant_context(team_id) do
    CredentialContext.new(%Grant{team_id: team_id}, %User{}, [], team_id)
  end

  defp legacy_key_context(user_id) do
    CredentialContext.new(%ApiKey{user_id: user_id, team_id: nil}, %User{id: user_id}, [], nil)
  end

  defp unique_id, do: System.unique_integer([:positive])
end
