defmodule PlausibleWeb.Plugs.AuthenticateOAuthTokenTest do
  use PlausibleWeb.ConnCase, async: true

  alias Plausible.Auth.CredentialContext
  alias Plausible.OAuth
  alias Plausible.OAuth.{Grant, ProtectedResources, Token}
  alias PlausibleWeb.Plugs.AuthenticateOAuthToken

  doctest PlausibleWeb.Plugs.AuthenticateOAuthToken, import: true

  setup [:create_user, :create_team]

  test "starts a credential context with the grant, its user, scopes and team", %{
    user: user,
    team: team
  } do
    access_token = Token.generate(:access).raw
    grant = insert(:oauth_grant, user: user, team: team, access_token: access_token)

    conn = authenticate(bypassed_conn(), access_token)

    refute conn.halted
    assert %CredentialContext{} = credential_context = conn.assigns.credential_context
    assert credential_context.user.id == user.id
    assert %Grant{} = credential_context.credential
    assert credential_context.credential.id == grant.id
    assert credential_context.scopes == ProtectedResources.mcp().scopes_supported
    assert credential_context.credential_team_id == team.id
    assert credential_context.team == nil
  end

  test "does not record the grant as used", %{user: user, team: team} do
    access_token = Token.generate(:access).raw
    grant = insert(:oauth_grant, user: user, team: team, access_token: access_token)

    refute authenticate(bypassed_conn(), access_token).halted

    assert %Grant{last_used_at: nil} = Plausible.Repo.reload!(grant)
  end

  test "halts on a missing token" do
    conn =
      bypassed_conn()
      |> get("/")
      |> AuthenticateOAuthToken.call(resource: ProtectedResources.mcp())

    assert conn.halted
    assert_matches ^strict_map(%{"error" => "unauthorized"}) = json_response(conn, 401)
  end

  test "points a caller with no token at the metadata document" do
    conn =
      bypassed_conn()
      |> get("/")
      |> AuthenticateOAuthToken.call(resource: ProtectedResources.mcp())

    assert [challenge] = get_resp_header(conn, "www-authenticate")

    assert challenge ==
             ~s(Bearer resource_metadata="#{PlausibleWeb.Endpoint.url()}/.well-known/oauth-protected-resource/mcp")
  end

  test "halts on an unknown token" do
    conn = authenticate(bypassed_conn(), "made-up")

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

    conn = authenticate(bypassed_conn(), access_token)

    assert conn.halted
    assert_matches ^strict_map(%{"error" => "invalid_token"}) = json_response(conn, 401)
  end

  test "halts on a revoked token", %{user: user, team: team} do
    access_token = Token.generate(:access).raw

    :oauth_grant
    |> insert(user: user, team: team, access_token: access_token)
    |> OAuth.revoke_grant()

    conn = authenticate(bypassed_conn(), access_token)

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
      |> AuthenticateOAuthToken.call(
        resource: %{resource_path: "/elsewhere", scopes_supported: []}
      )

    assert conn.halted
    assert_matches ^strict_map(%{"error" => "invalid_token"}) = json_response(conn, 401)
  end

  defp bypassed_conn() do
    build_conn()
    |> put_private(PlausibleWeb.FirstLaunchPlug, :skip)
    |> bypass_through(PlausibleWeb.Router)
  end

  defp authenticate(conn, access_token) do
    conn
    |> put_req_header("authorization", "Bearer #{access_token}")
    |> get("/")
    |> AuthenticateOAuthToken.call(resource: ProtectedResources.mcp())
  end
end
