defmodule PlausibleWeb.Api.ExternalSitesController.ListSitesAuthTest do
  use PlausibleWeb.ConnCase
  use Plausible

  alias Plausible.Repo

  @invalid "Invalid API key. Please make sure you're using a valid API key with access to the resource you've requested."
  @locked "This Plausible site is locked due to missing active subscription. In order to access it, the site owner should subscribe to a suitable plan"
  @upgrade "The account that owns this API key does not have access to Stats API. Please make sure you're using the API key of a subscriber account and that the subscription plan includes Stats API"

  on_ee do
    setup do
      user = new_user()
      site = new_site(owner: user)
      {:ok, user: user, site: site, team: site.team}
    end

    defp list_sites(key, query \\ "") do
      build_conn()
      |> put_req_header("authorization", "Bearer #{key.key}")
      |> get("/api/v1/sites" <> query)
    end

    defp domains(conn), do: Enum.map(json_response(conn, 200)["sites"], & &1["domain"])
    defp error(conn, status), do: json_response(conn, status)["error"]

    test "with an invalid API key" do
      assert error(list_sites(%{key: "invalid"}), 401) == @invalid
    end

    test "with a team API key, by a user who has left the team", %{team: team} do
      key = insert(:api_key, user: new_user(), team: team)
      assert error(list_sites(key), 401) == @invalid
    end

    test "with a legacy API key, for a team the user is not a member of", %{user: user} do
      key = insert(:api_key, user: user, team: nil)
      other = new_site()

      assert error(list_sites(key, "?team_id=#{other.team.identifier}"), 401) == @invalid
    end

    test "with a legacy API key, ignores an unknown team", %{user: user, site: site} do
      key = insert(:api_key, user: user, team: nil)
      assert domains(list_sites(key, "?team_id=#{Ecto.UUID.generate()}")) == [site.domain]
    end

    test "for a locked team", %{user: user, team: team} do
      team |> Ecto.Changeset.change(locked: true) |> Repo.update!()
      assert error(list_sites(insert(:api_key, user: user, team: team)), 402) == @locked
    end

    test "for a team without the Stats API", %{user: user, team: team} do
      subscribe_to_growth_plan(user)
      assert error(list_sites(insert(:api_key, user: user, team: team)), 402) == @upgrade
    end

    test "with an invalid limit", %{user: user} do
      key = insert(:api_key, user: user, team: nil)

      assert error(list_sites(key, "?limit=ten"), 400) ==
               "#/limit: Type mismatch. Expected Integer but got String."
    end
  end
end
