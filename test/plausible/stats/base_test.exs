defmodule Plausible.Stats.BaseTest do
  use Plausible.DataCase, async: true

  import Ecto.Query

  alias Plausible.ClickhouseRepo
  alias Plausible.Stats.{Base, DateTimeRange, QueryCore}

  @default_query_core %QueryCore{
    site_ids: [],
    utc_time_range: DateTimeRange.new!(~U[2026-01-01 00:00:00Z], ~U[2026-01-31 23:59:59Z]),
    site_native_stats_start_at: ~N[2026-01-01 00:00:00],
    now: ~U[2026-01-31 23:59:59Z],
    filters: [],
    sample_rate: nil,
    timezone: "Etc/UTC",
    input_date_range: :all
  }

  setup do
    {:ok, site: new_site()}
  end

  describe "base_event_query/1 with a QueryCore" do
    test "reads only the events of the sites in site_ids", %{site: site} do
      other_site = new_site()

      populate_stats(site, [
        build(:pageview, pathname: "/site", timestamp: ~N[2026-01-10 00:00:00])
      ])

      populate_stats(other_site, [
        build(:pageview, pathname: "/other_site", timestamp: ~N[2026-01-10 00:00:00])
      ])

      assert pathnames(query_core(site_ids: [site.id])) == ["/site"]
      assert pathnames(query_core(site_ids: [site.id, other_site.id])) == ["/other_site", "/site"]
    end

    test "reads only the events in utc_time_range", %{site: site} do
      query_core =
        query_core(
          site_ids: [site.id],
          utc_time_range: DateTimeRange.new!(~U[2026-01-10 00:00:00Z], ~U[2026-01-20 23:59:59Z])
        )

      populate_stats(site, [
        build(:pageview, pathname: "/before", timestamp: ~N[2026-01-09 23:59:59]),
        build(:pageview, pathname: "/in_range", timestamp: ~N[2026-01-15 00:00:00]),
        build(:pageview, pathname: "/after", timestamp: ~N[2026-01-21 00:00:00])
      ])

      assert pathnames(query_core) == ["/in_range"]
    end

    test "joins the sessions table for a session-only filter", %{site: site} do
      populate_stats(site, [
        build(:pageview, user_id: 1, pathname: "/landing", timestamp: ~N[2026-01-10 00:00:00]),
        build(:pageview, user_id: 1, pathname: "/next", timestamp: ~N[2026-01-10 00:01:00]),
        build(:pageview, user_id: 2, pathname: "/other", timestamp: ~N[2026-01-10 00:00:00]),
        build(:pageview, user_id: 2, pathname: "/next", timestamp: ~N[2026-01-10 00:01:00])
      ])

      filters = [[:is, "visit:entry_page", ["/landing"]]]
      query_core = query_core(site_ids: [site.id], filters: filters)

      assert pathnames(query_core) == ["/landing", "/next"]
    end

    test "reads only the sessions that match a has_done filter", %{site: site} do
      populate_stats(site, [
        build(:pageview, user_id: 1, pathname: "/signup", timestamp: ~N[2026-01-10 00:00:00]),
        build(:event,
          user_id: 1,
          name: "Signup",
          pathname: "/signup",
          timestamp: ~N[2026-01-10 00:01:00]
        ),
        build(:pageview, user_id: 2, pathname: "/other", timestamp: ~N[2026-01-10 00:00:00])
      ])

      filters = [[:has_done, [:is, "event:name", ["Signup"]]]]
      query_core = query_core(site_ids: [site.id], filters: filters)

      assert pathnames(query_core) == ["/signup", "/signup"]
    end
  end

  defp query_core(overrides) do
    struct!(@default_query_core, overrides)
  end

  defp pathnames(query_core) do
    from(e in Base.base_event_query(query_core), select: e.pathname)
    |> ClickhouseRepo.all()
    |> Enum.sort()
  end
end
