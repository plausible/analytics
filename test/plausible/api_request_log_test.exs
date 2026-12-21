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
    alias Plausible.Times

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

    describe "usage_by_hour/2" do
      test "counts the billable requests of each of the last 24 hours, oldest first", %{
        team: team,
        api_key: api_key
      } do
        hour = current_hour()

        record_at(team, api_key, DateTime.add(hour, 5, :minute))
        record_at(team, api_key, DateTime.add(hour, 10, :minute))
        record_at(team, api_key, DateTime.add(hour, -61, :minute))
        record_at(team, api_key, DateTime.add(hour, -23, :hour))
        record_at(team, api_key, DateTime.add(hour, 20, :minute), billable: false)
        WriteBuffer.flush()

        per_hour = ApiRequestLog.usage_by_hour(team, DateTime.add(hour, 30, :minute))

        assert length(per_hour) == 24
        assert hd(per_hour) == %{hour: DateTime.add(hour, -23, :hour), count: 1}
        assert List.last(per_hour) == %{hour: hour, count: 2}
        assert Enum.find(per_hour, &(&1.hour == DateTime.add(hour, -2, :hour))).count == 1
        assert Enum.sum_by(per_hour, & &1.count) == 4
      end

      test "does not count requests older than 24 hours", %{team: team, api_key: api_key} do
        hour = current_hour()

        record_at(team, api_key, DateTime.add(hour, -23 * 60 - 1, :minute))
        WriteBuffer.flush()

        per_hour = ApiRequestLog.usage_by_hour(team, hour)

        assert Enum.all?(per_hour, &(&1.count == 0))
      end

      test "does not count requests of other teams", %{team: team, api_key: api_key} do
        hour = current_hour()
        other_team = team_of(new_user(trial_expiry_date: Date.utc_today()))

        record_at(other_team, api_key, hour)
        WriteBuffer.flush()

        per_hour = ApiRequestLog.usage_by_hour(team, hour)

        assert Enum.all?(per_hour, &(&1.count == 0))
      end
    end

    describe "usage_breakdown/2" do
      test "counts the billable requests of each credential and site, most requests first", %{
        user: user,
        team: team,
        site: site,
        api_key: api_key
      } do
        hour = current_hour()
        grant = insert(:oauth_grant, user: user, team: team, client_name: "Claude")

        record_at(team, api_key, hour, site_id: site.id)
        record_at(team, grant, hour, site_id: site.id)
        record_at(team, grant, hour, site_id: site.id)
        record_at(team, grant, hour, site_id: nil)
        record_at(team, grant, hour, site_id: site.id, billable: false)
        WriteBuffer.flush()

        assert ApiRequestLog.usage_breakdown(team, hour) == %{
                 per_credential: [
                   %{type: "oauth_grant", label: "Claude", count: 3},
                   %{type: "api_key", label: api_key.key_prefix, count: 1}
                 ],
                 per_site: [
                   %{site_id: site.id, count: 3},
                   %{site_id: nil, count: 1}
                 ]
               }
      end

      test "sorts ties by credential type and ID, with requests without a site last", %{
        user: user,
        team: team,
        site: site
      } do
        hour = current_hour()
        other_site = new_site(owner: user)
        first_grant = insert(:oauth_grant, user: user, team: team, client_name: "First")
        second_grant = insert(:oauth_grant, user: user, team: team, client_name: "Second")
        api_key = insert(:api_key, user: user, team: team, id: second_grant.id + 1)

        record_at(team, second_grant, hour, site_id: nil)
        record_at(team, first_grant, hour, site_id: other_site.id)
        record_at(team, api_key, hour, site_id: site.id)
        WriteBuffer.flush()

        breakdown = ApiRequestLog.usage_breakdown(team, hour)

        assert Enum.map(breakdown.per_credential, & &1.label) == [
                 api_key.key_prefix,
                 "First",
                 "Second"
               ]

        assert breakdown.per_site == [
                 %{site_id: site.id, count: 1},
                 %{site_id: other_site.id, count: 1},
                 %{site_id: nil, count: 1}
               ]
      end

      test "does not count requests of other teams", %{team: team, api_key: api_key} do
        hour = current_hour()
        other_team = team_of(new_user(trial_expiry_date: Date.utc_today()))

        record_at(other_team, api_key, hour)
        WriteBuffer.flush()

        assert ApiRequestLog.usage_breakdown(team, hour) ==
                 %{per_credential: [], per_site: []}
      end

      test "counts the requests of the given hour only", %{team: team, api_key: api_key} do
        hour = DateTime.add(current_hour(), -1, :hour)

        record_at(team, api_key, DateTime.add(hour, -1, :second))
        record_at(team, api_key, hour)
        record_at(team, api_key, DateTime.add(hour, 1, :hour))
        WriteBuffer.flush()

        assert ApiRequestLog.usage_breakdown(team, hour) == %{
                 per_credential: [%{type: "api_key", label: api_key.key_prefix, count: 1}],
                 per_site: [%{site_id: nil, count: 1}]
               }
      end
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

    defp record_at(team, credential, timestamp, overrides \\ []) do
      entry = Entry.new(entry_attrs(team, credential, overrides))
      :ok = WriteBuffer.insert(%{entry | timestamp: timestamp})
    end

    defp current_hour, do: Times.beginning_of_hour(DateTime.utc_now(:second))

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
