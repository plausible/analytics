defmodule Plausible.ApiRequestLogTest do
  use Plausible.DataCase, async: false

  @moduletag :ee_only

  on_ee do
    import ExUnit.CaptureLog

    alias Plausible.ApiRequestLog
    alias Plausible.ApiRequestLog.Entry
    alias Plausible.ApiRequestLog.HourlyUsage
    alias Plausible.ApiRequestLog.WriteBuffer
    alias Plausible.ClickhouseRepo

    setup do
      user = new_user(trial_expiry_date: Date.utc_today())
      team = team_of(user)
      api_key = insert(:api_key, user: user, team: team)
      site = new_site(owner: user)

      {:ok, user: user, team: team, site: site, api_key: api_key}
    end

    describe "record/1" do
      test "records a request made with an API key", %{
        user: user,
        team: team,
        site: site,
        api_key: api_key
      } do
        before_record = DateTime.utc_now(:second)

        :ok =
          ApiRequestLog.record(%{
            team_id: team.id,
            site_id: site.id,
            credential: api_key,
            interface: :rest,
            operation: "POST /api/v2/query",
            tool: "query_stats",
            status: 200,
            billable: true,
            request_id: "F-request-id",
            user_agent: "python-requests/2.32.3"
          })

        assert_matches [
                         %Entry{
                           timestamp: timestamp,
                           team_id: ^team.id,
                           site_id: ^site.id,
                           user_id: ^user.id,
                           credential_type: "api_key",
                           credential_id: ^api_key.id,
                           credential_label: ^api_key.key_prefix,
                           interface: "rest",
                           operation: "POST /api/v2/query",
                           tool: "query_stats",
                           status: 200,
                           billable: true,
                           request_id: "F-request-id",
                           user_agent: "python-requests/2.32.3"
                         }
                       ] = recorded_entries(team)

        assert DateTime.compare(timestamp, before_record) != :lt
      end

      test "records a request made with an OAuth grant", %{user: user, team: team} do
        grant = insert(:oauth_grant, user: user, team: team, client_name: "Claude")

        :ok =
          ApiRequestLog.record(
            entry_attrs(team, grant, interface: :mcp, operation: "tools/call", tool: "list_sites")
          )

        assert_matches [
                         %Entry{
                           user_id: ^user.id,
                           credential_type: "oauth_grant",
                           credential_id: ^grant.id,
                           credential_label: "Claude",
                           interface: "mcp",
                           operation: "tools/call",
                           tool: "list_sites"
                         }
                       ] = recorded_entries(team)
      end

      test "labels an OAuth grant without a client name with its client ID", %{
        user: user,
        team: team
      } do
        grant = insert(:oauth_grant, user: user, team: team, client_name: nil)

        :ok = ApiRequestLog.record(entry_attrs(team, grant, []))

        assert [%Entry{credential_label: "https://client.example.com/oauth-metadata"}] =
                 recorded_entries(team)
      end

      test "records an empty tool when the request used no tool", %{
        team: team,
        api_key: api_key
      } do
        :ok = ApiRequestLog.record(entry_attrs(team, api_key, tool: nil))

        assert [%Entry{tool: ""}] = recorded_entries(team)
      end

      test "records site 0 when the request has no site", %{team: team, api_key: api_key} do
        :ok = ApiRequestLog.record(entry_attrs(team, api_key, site_id: nil))

        assert [%Entry{site_id: 0}] = recorded_entries(team)
      end

      test "records team 0 when the team is not known", %{api_key: api_key} do
        :ok = ApiRequestLog.record(entry_attrs(nil, api_key, []))

        assert [%Entry{team_id: 0}] = recorded_entries_of(api_key)
      end

      test "records a 2xx that the caller marks as not billable", %{
        team: team,
        api_key: api_key
      } do
        :ok = ApiRequestLog.record(entry_attrs(team, api_key, status: 200, billable: false))

        assert [%Entry{status: 200, billable: false}] = recorded_entries(team)
      end

      test "logs the error and returns :ok when recording fails", %{
        team: team,
        api_key: api_key
      } do
        log =
          capture_log(fn ->
            assert :ok = ApiRequestLog.record(entry_attrs(team, api_key, request_id: nil))
          end)

        assert log =~ "Failed to record API request"
        assert recorded_entries(team) == []
      end

      for {field, max_bytes} <- [request_id: 200, user_agent: 256] do
        @field field
        @max_bytes max_bytes

        test "truncates the #{field} to #{max_bytes} bytes", %{team: team, api_key: api_key} do
          assert recorded(team, api_key, @field, String.duplicate("a", 300)) ==
                   String.duplicate("a", @max_bytes)
        end

        test "drops a #{field} character that the #{max_bytes}-byte truncation splits", %{
          team: team,
          api_key: api_key
        } do
          assert recorded(team, api_key, @field, String.duplicate("a", @max_bytes - 1) <> "é") ==
                   String.duplicate("a", @max_bytes - 1)
        end

        test "drops invalid UTF-8 bytes from the #{field}", %{team: team, api_key: api_key} do
          assert recorded(team, api_key, @field, "python-requests\xFF") == "python-requests"
        end
      end
    end

    describe "billable_requests_this_hour/2" do
      test "counts the billable requests of the team", %{team: team, api_key: api_key} do
        before_record = DateTime.utc_now(:second)

        :ok = ApiRequestLog.record(entry_attrs(team, api_key, billable: true))
        :ok = ApiRequestLog.record(entry_attrs(team, api_key, billable: true))
        :ok = ApiRequestLog.record(entry_attrs(team, api_key, billable: false))
        WriteBuffer.flush()

        assert ApiRequestLog.billable_requests_this_hour(team, before_record) == 2
      end

      test "does not count requests of other teams", %{team: team, api_key: api_key} do
        before_record = DateTime.utc_now(:second)
        other_team = team_of(new_user(trial_expiry_date: Date.utc_today()))

        :ok = ApiRequestLog.record(entry_attrs(other_team, api_key, []))
        WriteBuffer.flush()

        assert ApiRequestLog.billable_requests_this_hour(team, before_record) == 0
      end

      test "does not count requests of earlier hours", %{team: team, api_key: api_key} do
        :ok = ApiRequestLog.record(entry_attrs(team, api_key, []))
        WriteBuffer.flush()
        next_hour = DateTime.add(DateTime.utc_now(:second), 1, :hour)

        assert ApiRequestLog.billable_requests_this_hour(team, next_hour) == 0
      end
    end

    describe "billable_requests_this_hour_by_team/1" do
      test "counts the billable requests of each team", %{team: team, api_key: api_key} do
        before_record = DateTime.utc_now(:second)
        other_team = team_of(new_user(trial_expiry_date: Date.utc_today()))

        :ok = ApiRequestLog.record(entry_attrs(team, api_key, []))
        :ok = ApiRequestLog.record(entry_attrs(team, api_key, []))
        :ok = ApiRequestLog.record(entry_attrs(other_team, api_key, []))
        WriteBuffer.flush()

        counts = Map.new(ApiRequestLog.billable_requests_this_hour_by_team(before_record))

        assert counts[team.id] == 2
        assert counts[other_team.id] == 1
      end

      test "does not count requests that are not billable or have no team", %{
        team: team,
        api_key: api_key
      } do
        before_record = DateTime.utc_now(:second)

        :ok = ApiRequestLog.record(entry_attrs(team, api_key, billable: false))
        :ok = ApiRequestLog.record(entry_attrs(nil, api_key, []))
        WriteBuffer.flush()

        counts = Map.new(ApiRequestLog.billable_requests_this_hour_by_team(before_record))

        refute Map.has_key?(counts, team.id)
        refute Map.has_key?(counts, 0)
      end

      test "does not count requests of earlier hours", %{team: team, api_key: api_key} do
        :ok = ApiRequestLog.record(entry_attrs(team, api_key, []))
        WriteBuffer.flush()
        next_hour = DateTime.add(DateTime.utc_now(:second), 1, :hour)

        counts = Map.new(ApiRequestLog.billable_requests_this_hour_by_team(next_hour))

        refute Map.has_key?(counts, team.id)
      end
    end

    test "hourly usage is available as soon as the poller starts", %{team: team, api_key: api_key} do
      :ok = ApiRequestLog.record(entry_attrs(team, api_key, []))
      WriteBuffer.flush()

      assert :ok = Supervisor.terminate_child(Plausible.Supervisor, HourlyUsage)
      assert {:ok, _pid} = Supervisor.restart_child(Plausible.Supervisor, HourlyUsage)

      assert HourlyUsage.count(team.id, DateTime.utc_now(:second)) == 1
    end

    describe "hourly usage during a ClickHouse outage" do
      @describetag :capture_log

      setup %{team: team, api_key: api_key} do
        entry = Entry.new(entry_attrs(team, api_key, []))
        entry = %{entry | timestamp: DateTime.add(entry.timestamp, 1, :minute)}
        :ok = WriteBuffer.insert(entry)
        WriteBuffer.flush()

        assert eventually(fn ->
                 count = HourlyUsage.count(team.id, DateTime.utc_now(:second))
                 {count == 1, count}
               end) == 1

        on_exit(fn ->
          Supervisor.restart_child(Plausible.Supervisor, ClickhouseRepo)
        end)

        {:ok, entry: entry}
      end

      test "counts requests written during the outage after the poller recovers", %{
        team: team,
        entry: entry
      } do
        assert :ok = Supervisor.terminate_child(Plausible.Supervisor, ClickhouseRepo)

        assert eventually(fn ->
                 log = capture_log(fn -> Process.sleep(100) end)
                 {log =~ "Failed to load hourly API usage", :ok}
               end) == :ok

        :ok = WriteBuffer.insert(entry)
        WriteBuffer.flush()

        [{_, hour, _}] = :ets.lookup(HourlyUsage, team.id)
        assert HourlyUsage.count(team.id, DateTime.from_unix!(hour)) == 1

        assert {:ok, _pid} = Supervisor.restart_child(Plausible.Supervisor, ClickhouseRepo)

        assert eventually(fn ->
                 count = HourlyUsage.count(team.id, DateTime.utc_now(:second))
                 {count == 2, count}
               end) == 2
      end

      test "returns unavailable in the next hour while the poller is still failing", %{
        team: team,
        entry: entry
      } do
        assert :ok = Supervisor.terminate_child(Plausible.Supervisor, ClickhouseRepo)

        assert eventually(fn ->
                 log = capture_log(fn -> Process.sleep(100) end)
                 {log =~ "Failed to load hourly API usage", :ok}
               end) == :ok

        :ok = WriteBuffer.insert(entry)
        WriteBuffer.flush()

        [{_, hour, _}] = :ets.lookup(HourlyUsage, team.id)
        cached_hour = DateTime.from_unix!(hour)
        assert HourlyUsage.count(team.id, cached_hour) == 1
        assert HourlyUsage.count(team.id, DateTime.add(cached_hour, 1, :hour)) == :unavailable
      end
    end

    defp entry_attrs(team, credential, overrides) do
      Enum.into(overrides, %{
        team_id: team && team.id,
        site_id: nil,
        credential: credential,
        interface: :rest,
        operation: "POST /api/v2/query",
        tool: "query_stats",
        status: 200,
        billable: true,
        request_id: "F-request-id",
        user_agent: "python-requests/2.32.3"
      })
    end

    defp recorded(team, api_key, field, value) do
      :ok = ApiRequestLog.record(entry_attrs(team, api_key, [{field, value}]))
      [entry] = recorded_entries(team)
      Map.fetch!(entry, field)
    end

    defp recorded_entries(team) do
      WriteBuffer.flush()

      from(e in Entry, where: e.team_id == ^team.id)
      |> Plausible.ClickhouseRepo.all()
    end

    defp recorded_entries_of(api_key) do
      WriteBuffer.flush()

      from(e in Entry, where: e.credential_type == "api_key" and e.credential_id == ^api_key.id)
      |> Plausible.ClickhouseRepo.all()
    end
  end
end
