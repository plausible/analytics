defmodule PlausibleWeb.Plugs.AuthorizePluginsAPITest do
  use PlausibleWeb.ConnCase, async: true

  alias Plausible.Plugins.API.Tokens
  alias PlausibleWeb.Plugs.AuthorizePluginsAPI
  alias Plausible.Repo

  import Plug.Conn

  test "plug passes when a token is found" do
    %{id: site_id} = site = insert(:site, domain: "pass.example.com")
    {:ok, _, raw} = Tokens.create(site, "Some token")

    credentials = "Basic " <> Base.encode64("#{site.domain}:#{raw}")

    conn =
      build_conn()
      |> put_req_header("authorization", credentials)
      |> AuthorizePluginsAPI.call()

    refute conn.halted
    assert %Plausible.Site{id: ^site_id} = conn.assigns.authorized_site
  end

  test "plug passes when a token is found, no domain provided" do
    %{id: site_id} = site = insert(:site, domain: "pass.example.com")
    {:ok, _, raw} = Tokens.create(site, "Some token")

    credentials = "Basic " <> Base.encode64(raw)

    conn =
      build_conn()
      |> put_req_header("authorization", credentials)
      |> AuthorizePluginsAPI.call()

    refute conn.halted
    assert %Plausible.Site{id: ^site_id} = conn.assigns.authorized_site
  end

  test "plug halts when a token is not found" do
    site = insert(:site, domain: "pass.example.com")

    credentials = "Basic " <> Base.encode64("#{site.domain}:invalid-token")

    conn =
      build_conn()
      |> put_req_header("authorization", credentials)
      |> AuthorizePluginsAPI.call()

    assert conn.halted

    assert json_response(conn, 401) == %{
             "errors" => [
               %{"detail" => "Plugins API: unauthorized"}
             ]
           }
  end

  test "plug halts when no authorization header is passed" do
    conn =
      build_conn()
      |> AuthorizePluginsAPI.call()

    assert conn.halted

    assert json_response(conn, 401) == %{
             "errors" => [
               %{"detail" => "Plugins API: unauthorized"}
             ]
           }
  end

  test "plug optionally doesn't halt when no authorization header is passed" do
    conn =
      build_conn()
      |> AuthorizePluginsAPI.call(send_error?: false)

    refute conn.halted
  end

  describe "recording when the token was last used" do
    test "records the first use" do
      {:ok, token, raw} = Tokens.create(insert(:site), "Some token")
      now = NaiveDateTime.utc_now(:second)

      refute authorize(raw).halted

      token = Repo.reload!(token)
      assert NaiveDateTime.diff(token.last_used_at, now, :second) >= 0
    end

    test "keeps a use recorded less than 5 minutes ago" do
      {:ok, token, raw} = Tokens.create(insert(:site), "Some token")
      recorded_use = NaiveDateTime.shift(NaiveDateTime.utc_now(:second), minute: -4)
      token |> Ecto.Changeset.change(last_used_at: recorded_use) |> Repo.update!()

      refute authorize(raw).halted

      assert Repo.reload!(token).last_used_at == recorded_use
    end

    test "records a new use when the recorded use is 5 minutes old" do
      {:ok, token, raw} = Tokens.create(insert(:site), "Some token")
      recorded_use = NaiveDateTime.shift(NaiveDateTime.utc_now(:second), minute: -5)
      token |> Ecto.Changeset.change(last_used_at: recorded_use) |> Repo.update!()

      refute authorize(raw).halted

      assert NaiveDateTime.after?(Repo.reload!(token).last_used_at, recorded_use)
    end
  end

  defp authorize(raw_token) do
    build_conn()
    |> put_req_header("authorization", "Basic " <> Base.encode64(raw_token))
    |> AuthorizePluginsAPI.call()
  end
end
