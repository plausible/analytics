defmodule PlausibleWeb.Plugs.AuthorizeOAuthAPITest do
  use PlausibleWeb.ConnCase, async: true

  alias Plausible.Auth.Access
  alias Plausible.OAuth
  alias Plausible.OAuth.{Grant, ProtectedResources, Token}
  alias PlausibleWeb.Plugs.AuthorizeOAuthAPI

  doctest PlausibleWeb.Plugs.AuthorizeOAuthAPI, import: true

  setup [:create_user, :create_team]

  test "assigns access with the user, team, role, granted scopes and credential", %{
    user: user,
    team: team
  } do
    access_token = Token.generate(:access).raw
    grant = insert(:oauth_grant, user: user, team: team, access_token: access_token)

    conn = authorize(bypassed_conn(), access_token)

    refute conn.halted
    assert %Access{} = access = conn.assigns.access
    assert access.user.id == user.id
    assert access.team.id == team.id
    assert %Ecto.Association.NotLoaded{} != access.team.subscription
    assert access.team_role == :owner
    assert access.scopes == ProtectedResources.mcp().scopes_supported
    assert %Grant{} = access.credential
    assert access.credential.id == grant.id
    assert access.site == nil
  end

  describe "recording when the grant was last used" do
    test "does not set last_used_at on a revoked token", %{user: user, team: team} do
      access_token = Token.generate(:access).raw

      grant =
        insert(:oauth_grant,
          user: user,
          team: team,
          access_token: access_token,
          revoked_at: NaiveDateTime.utc_now(:second)
        )

      assert authorize(bypassed_conn(), access_token).halted

      assert %Grant{last_used_at: nil} = Plausible.Repo.reload!(grant)
    end

    test "sets last_used_at on a grant that's never been used before", %{user: user, team: team} do
      access_token = Token.generate(:access).raw
      grant = insert(:oauth_grant, user: user, team: team, access_token: access_token)
      assert is_nil(grant.last_used_at)
      refute authorize(bypassed_conn(), access_token).halted

      assert %Grant{last_used_at: %NaiveDateTime{}} = Plausible.Repo.reload!(grant)
    end

    test "does not overwrite last_used_at if it's within the last 5 minutes", %{
      user: user,
      team: team
    } do
      access_token = Token.generate(:access).raw
      one_minute_ago = :second |> NaiveDateTime.utc_now() |> NaiveDateTime.add(-1, :minute)

      grant =
        insert(:oauth_grant,
          user: user,
          team: team,
          access_token: access_token,
          last_used_at: one_minute_ago
        )

      refute authorize(bypassed_conn(), access_token).halted

      assert_matches %Grant{last_used_at: ^one_minute_ago} = Plausible.Repo.reload!(grant)
    end

    test "overwrites last_used_at if it's older than 5 minutes", %{user: user, team: team} do
      access_token = Token.generate(:access).raw
      ten_minutes_ago = :second |> NaiveDateTime.utc_now() |> NaiveDateTime.add(-10, :minute)

      grant =
        insert(:oauth_grant,
          user: user,
          team: team,
          access_token: access_token,
          last_used_at: ten_minutes_ago
        )

      refute authorize(bypassed_conn(), access_token).halted

      assert %Grant{last_used_at: last_used_at} = Plausible.Repo.reload!(grant)
      assert NaiveDateTime.after?(last_used_at, ten_minutes_ago)
    end
  end

  test "assigns the role the user currently holds, not the one they had", %{
    user: user,
    team: team
  } do
    access_token = Token.generate(:access).raw
    insert(:oauth_grant, user: user, team: team, access_token: access_token)

    Plausible.Repo.get_by!(Plausible.Teams.Membership, user_id: user.id, team_id: team.id)
    |> Ecto.Changeset.change(role: :viewer)
    |> Plausible.Repo.update!()

    assert authorize(bypassed_conn(), access_token).assigns.access.team_role == :viewer
  end

  test "halts once the user is demoted to a role that cannot hold a grant", %{
    user: user,
    team: team
  } do
    access_token = Token.generate(:access).raw
    insert(:oauth_grant, user: user, team: team, access_token: access_token)

    Plausible.Repo.get_by!(Plausible.Teams.Membership, user_id: user.id, team_id: team.id)
    |> Ecto.Changeset.change(role: :guest)
    |> Plausible.Repo.update!()

    conn = authorize(bypassed_conn(), access_token)

    assert conn.halted
    assert_matches ^strict_map(%{"error" => "invalid_token"}) = json_response(conn, 401)
  end

  test "halts once the user is no longer a member of the team, but does not by itself revoke the token",
       %{user: user, team: team} do
    access_token = Token.generate(:access).raw
    insert(:oauth_grant, user: user, team: team, access_token: access_token)

    remove_from_team(user, team)

    conn = authorize(bypassed_conn(), access_token)

    assert conn.halted
    assert_matches ^strict_map(%{"error" => "invalid_token"}) = json_response(conn, 401)

    assert ["Bearer resource_metadata=" <> _ = challenge] =
             get_resp_header(conn, "www-authenticate")

    assert challenge =~ ~s(error="invalid_token")

    assert %Grant{revoked_at: nil} =
             Plausible.Repo.get_by!(Grant, access_token_hash: Token.hash(access_token))
  end

  test "halts on a missing token" do
    conn =
      bypassed_conn() |> get("/") |> AuthorizeOAuthAPI.call(resource: ProtectedResources.mcp())

    assert conn.halted
    assert_matches ^strict_map(%{"error" => "unauthorized"}) = json_response(conn, 401)
  end

  test "points a caller with no token at the metadata document" do
    conn =
      bypassed_conn() |> get("/") |> AuthorizeOAuthAPI.call(resource: ProtectedResources.mcp())

    assert [challenge] = get_resp_header(conn, "www-authenticate")

    assert challenge ==
             ~s(Bearer resource_metadata="#{PlausibleWeb.Endpoint.url()}/.well-known/oauth-protected-resource/mcp")
  end

  test "halts on an unknown token" do
    conn = authorize(bypassed_conn(), "made-up")

    assert conn.halted
    assert_matches ^strict_map(%{"error" => "invalid_token"}) = json_response(conn, 401)
  end

  test "halts on an expired token", %{user: user, team: team} do
    access_token = Token.generate(:access).raw

    insert(:oauth_grant,
      user: user,
      team: team,
      access_token: access_token,
      access_token_expires_at: NaiveDateTime.utc_now(:second)
    )

    conn = authorize(bypassed_conn(), access_token)

    assert conn.halted
    assert_matches ^strict_map(%{"error" => "invalid_token"}) = json_response(conn, 401)
  end

  test "halts on a revoked token", %{user: user, team: team} do
    access_token = Token.generate(:access).raw

    :oauth_grant
    |> insert(user: user, team: team, access_token: access_token)
    |> OAuth.revoke_grant()

    conn = authorize(bypassed_conn(), access_token)

    assert conn.halted
    assert_matches ^strict_map(%{"error" => "invalid_token"}) = json_response(conn, 401)
  end

  test "halts on a token issued for another resource", %{user: user, team: team} do
    access_token = Token.generate(:access).raw
    insert(:oauth_grant, user: user, team: team, access_token: access_token)

    conn =
      bypassed_conn()
      |> put_req_header("authorization", "Bearer #{access_token}")
      |> get("/")
      |> AuthorizeOAuthAPI.call(resource: %{resource_path: "/elsewhere", scopes_supported: []})

    assert conn.halted
    assert_matches ^strict_map(%{"error" => "invalid_token"}) = json_response(conn, 401)
  end

  defp bypassed_conn() do
    build_conn()
    |> put_private(PlausibleWeb.FirstLaunchPlug, :skip)
    |> bypass_through(PlausibleWeb.Router)
  end

  defp authorize(conn, access_token) do
    conn
    |> put_req_header("authorization", "Bearer #{access_token}")
    |> get("/")
    |> AuthorizeOAuthAPI.call(resource: ProtectedResources.mcp())
  end

  defp remove_from_team(user, team) do
    Plausible.Repo.get_by!(Plausible.Teams.Membership, user_id: user.id, team_id: team.id)
    |> Plausible.Repo.delete!()
  end
end
