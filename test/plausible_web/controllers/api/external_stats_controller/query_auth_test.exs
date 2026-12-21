defmodule PlausibleWeb.Api.ExternalStatsController.QueryAuthTest do
  use PlausibleWeb.ConnCase

  alias Plausible.Repo

  @missing_key "Missing API key. Please use a valid Plausible API key as a Bearer Token."
  @invalid "Invalid API key or site ID. Please make sure you're using a valid API key with access to the site you've requested."
  @missing_site "Missing site ID. Please provide the required site_id parameter with your request."
  @locked "This Plausible site is locked due to missing active subscription. In order to access it, the site owner should subscribe to a suitable plan"
  @upgrade "The account that owns this API key does not have access to Stats API. Please make sure you're using the API key of a subscriber account and that the subscription plan includes Stats API"

  setup do
    user = new_user()
    site = new_site(owner: user)
    {:ok, user: user, site: site, team: site.team}
  end

  defp team_key(user, team), do: insert(:api_key, user: user, team: team)
  defp legacy_key(user), do: insert(:api_key, user: user, team: nil)

  defp query(key_or_nil, params) do
    conn = build_conn()

    conn =
      if key_or_nil,
        do: put_req_header(conn, "authorization", "Bearer #{key_or_nil.key}"),
        else: conn

    post(
      conn,
      "/api/v2/query",
      Map.merge(%{"metrics" => ["visitors"], "date_range" => "all"}, params)
    )
  end

  defp query_site(key, site), do: query(key, %{"site_id" => site.domain})

  defp error(conn, status), do: json_response(conn, status)["error"]

  test "without an API key", %{site: site} do
    assert error(query(nil, %{"site_id" => site.domain}), 401) == @missing_key
  end

  test "with an invalid API key", %{site: site} do
    assert error(query(%{key: "invalid"}, %{"site_id" => site.domain}), 401) == @invalid
  end

  test "with an invalid API key and no site ID" do
    assert error(query(%{key: "invalid"}, %{}), 401) == @invalid
  end

  test "without a site ID", %{user: user, team: team} do
    assert error(query(team_key(user, team), %{}), 400) == @missing_site
  end

  test "with an empty site ID", %{user: user, team: team} do
    assert error(query(team_key(user, team), %{"site_id" => ""}), 400) == @missing_site
  end

  test "with an unknown site", %{user: user, team: team} do
    assert error(query(team_key(user, team), %{"site_id" => "unknown.example.com"}), 401) ==
             @invalid
  end

  test "with a team API key for a site of its team", %{user: user, site: site, team: team} do
    assert query_site(team_key(user, team), site).status == 200
  end

  test "for a locked team", %{user: user, site: site, team: team} do
    team |> Ecto.Changeset.change(locked: true) |> Repo.update!()
    assert error(query_site(team_key(user, team), site), 402) == @locked
  end

  @tag :ee_only
  test "for a team without the Stats API", %{user: user, site: site, team: team} do
    subscribe_to_growth_plan(user)
    assert error(query_site(team_key(user, team), site), 402) == @upgrade
  end

  test "401 has priority over 402 for a locked site the user cannot access", %{
    user: user,
    team: team
  } do
    other = new_site()
    other.team |> Ecto.Changeset.change(locked: true) |> Repo.update!()

    assert error(query_site(team_key(user, team), other), 401) == @invalid
    assert error(query_site(legacy_key(user), other), 401) == @invalid
  end

  describe "with a legacy API key" do
    test "for a site of the user's team", %{user: user, site: site} do
      assert query_site(legacy_key(user), site).status == 200
    end

    test "for a site of another team the user is a member of", %{user: user} do
      other = new_site()
      add_member(other.team, user: user, role: :viewer)

      assert query_site(legacy_key(user), other).status == 200
    end

    for role <- [:viewer, :editor] do
      @tag :capture_log
      test "for a site the user is a guest #{role} of", %{user: user} do
        other = new_site()
        add_guest(other, user: user, role: unquote(role))

        assert query_site(legacy_key(user), other).status == 200
      end
    end

    @tag :capture_log
    test "for a site the user has no access to", %{user: user} do
      assert error(query_site(legacy_key(user), new_site()), 401) == @invalid
    end

    @tag :capture_log
    test "for a site of a team the user is a guest of elsewhere", %{user: user} do
      other = new_site()
      add_guest(other, user: user, role: :viewer)
      sibling = new_site(team: other.team)

      assert error(query_site(legacy_key(user), sibling), 401) == @invalid
    end
  end

  describe "with a team API key" do
    @tag :capture_log
    test "for a site of another team the user is a member of", %{user: user, team: team} do
      other = new_site()
      add_member(other.team, user: user, role: :admin)

      assert error(query_site(team_key(user, team), other), 401) == @invalid
    end

    @tag :capture_log
    test "for a site of another team the user is a guest of", %{user: user, team: team} do
      other = new_site()
      add_guest(other, user: user, role: :editor)

      assert error(query_site(team_key(user, team), other), 401) == @invalid
    end

    @tag :capture_log
    test "for a site of its team, by a user who is now only a guest of that site" do
      owner = new_user()
      site = new_site(owner: owner)
      user = new_user()
      add_guest(site, user: user, role: :viewer)

      assert query_site(team_key(user, site.team), site).status == 200
    end

    @tag :capture_log
    test "for a site of its team, by a user who has left the team" do
      site = new_site()
      user = new_user()

      assert error(query_site(team_key(user, site.team), site), 401) == @invalid
    end
  end

  @tag :ee_only
  @tag :capture_log
  test "a super admin gets no special access", %{user: user, site: site, team: team} do
    patch_env(:super_admin_user_ids, [user.id])

    assert error(query_site(team_key(user, team), new_site()), 401) == @invalid
    assert error(query_site(legacy_key(user), new_site()), 401) == @invalid

    team |> Ecto.Changeset.change(locked: true) |> Repo.update!()
    assert error(query_site(team_key(user, team), site), 402) == @locked
  end

  describe "rate limits" do
    @burst "Too many API requests in a short period of time. The limit is 0 per 10 seconds. Please throttle your requests."

    defp burst_limit(limit) do
      patch_env(PlausibleWeb.Api.RateLimit,
        legacy_per_user_hourly_request_limit: 600,
        burst_request_limit: limit,
        burst_period_seconds: 10
      )
    end

    @tag :capture_log
    test "over the burst limit", %{user: user, site: site, team: team} do
      burst_limit(0)
      assert error(query_site(team_key(user, team), site), 429) == @burst
    end

    @tag :capture_log
    test "over the burst limit, a team API key's failed requests", %{user: user, team: team} do
      burst_limit(0)
      key = team_key(user, team)

      assert error(query(key, %{}), 429) == @burst
      assert error(query(key, %{"site_id" => "unknown.example.com"}), 429) == @burst
      assert error(query_site(key, new_site()), 429) == @burst
    end

    @tag :capture_log
    test "over the burst limit, a legacy API key's failed requests", %{user: user} do
      burst_limit(0)
      key = legacy_key(user)

      assert error(query(key, %{}), 429) == @burst
      assert error(query(key, %{"site_id" => "unknown.example.com"}), 429) == @burst
      assert error(query_site(key, new_site()), 429) == @burst
    end

    @tag :capture_log
    test "a legacy API key's failed requests don't spend the burst limit of the site's team",
         %{user: user} do
      burst_limit(1)
      owner = new_user()
      other = new_site(owner: owner)
      key = legacy_key(user)

      assert error(query_site(key, other), 401) == @invalid
      assert query_site(team_key(owner, other.team), other).status == 200
      assert json_response(query_site(key, other), 429)
    end

    @tag :capture_log
    test "a legacy API key's successful requests don't spend the burst limit of the site's team",
         %{user: user} do
      burst_limit(1)
      owner = new_user()
      other_site = new_site(owner: owner)
      add_guest(other_site, user: user, role: :viewer)

      assert query_site(legacy_key(user), other_site).status == 200
      assert query_site(team_key(owner, other_site.team), other_site).status == 200
    end

    @tag :capture_log
    test "over the burst limit, a team API key of a user who has left the team" do
      burst_limit(0)
      site = new_site()
      user = new_user()

      assert error(query_site(team_key(user, site.team), site), 429) == @burst
    end

    @tag :ee_only
    test "over the team's hourly limit", %{user: user, site: site, team: team} do
      team |> Ecto.Changeset.change(hourly_api_request_limit: 2) |> Repo.update!()
      key = team_key(user, team)

      for _ <- 1..2, do: assert(query_site(key, site).status == 200)

      assert throttled =
               eventually(fn ->
                 flush_api_request_log()
                 conn = query_site(key, site)
                 {conn.status == 429, conn}
               end)

      assert error(throttled, 429) ==
               "Too many API requests. The limit is 2 per hour. Please contact us to request more capacity."
    end

    @tag :ee_only
    @tag :capture_log
    test "a legacy API key counts against the hourly limit of the site's team", %{user: user} do
      other = new_site()
      other.team |> Ecto.Changeset.change(hourly_api_request_limit: 2) |> Repo.update!()
      add_guest(other, user: user, role: :viewer)
      key = legacy_key(user)

      for _ <- 1..2, do: assert(query_site(key, other).status == 200)

      assert eventually(fn ->
               flush_api_request_log()
               conn = query_site(key, other)
               {conn.status == 429, conn}
             end)
    end
  end
end
