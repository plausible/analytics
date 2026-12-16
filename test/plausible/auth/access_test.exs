defmodule Plausible.Auth.AccessTest do
  use Plausible.DataCase, async: true
  use Plausible.Teams.Test

  alias Plausible.Auth.Access

  setup do
    user = new_user()
    site = new_site(owner: user)
    team = site |> Repo.preload(:team) |> Map.fetch!(:team) |> Repo.preload(:subscription)

    access = %Access{credential: nil, user: user, team: team, team_role: :owner, scopes: []}

    {:ok, access: access, site: site}
  end

  describe "resolve/3" do
    test "loads the team with its subscription and the user's current role" do
      owner = new_user()
      site = new_site(owner: owner)
      team = team_of(owner)
      viewer = add_member(team, role: :viewer)
      credential = %{scopes: ["a"]}

      assert {:ok, %Access{} = access} = Access.resolve(credential, viewer, team.id)
      assert access.team.id == team.id
      refute match?(%Ecto.Association.NotLoaded{}, access.team.subscription)
      assert access.team_role == :viewer
      assert access.user == viewer
      assert access.credential == credential
      assert access.scopes == ["a"]
      assert access.site == nil

      assert {:ok, access} = Access.put_site(access, site.domain)
      assert access.site.team == access.team
    end

    test "refuses a user who is not a member of the team" do
      team = new_site().team
      assert Access.resolve(%{scopes: []}, new_user(), team.id) == {:error, :not_a_member}
    end
  end

  describe "put_site/2" do
    test "puts the team's site, sharing the loaded team", %{access: access, site: site} do
      assert {:ok, %Access{site: found}} = Access.put_site(access, site.domain)
      assert found.id == site.id
      assert found.team == access.team
    end

    test "finds the team's site by its previous domain", %{access: access} do
      site = new_site(owner: access.user, domain_changed_from: "old.example.com")

      assert {:ok, %Access{site: found}} = Access.put_site(access, "old.example.com")
      assert found.id == site.id
    end

    test "does not find another team's site", %{access: access} do
      other = new_site()
      assert Access.put_site(access, other.domain) == {:error, :site_not_found}
    end

    on_ee do
      test "does not find a consolidated view", %{access: access} do
        new_site(owner: access.user)
        cv = new_consolidated_view(access.team)
        assert Access.put_site(access, cv.domain) == {:error, :site_not_found}
      end
    end

    test "does not resolve sites for guests", %{access: access, site: site} do
      assert Access.put_site(%{access | team_role: :guest}, site.domain) ==
               {:error, :site_not_found}
    end
  end

  test "require_scope/2", %{access: access} do
    access = %{access | scopes: ["a"]}
    assert Access.require_scope(access, "a") == :ok
    assert Access.require_scope(access, "b") == {:error, :insufficient_scope}
  end

  test "require_team_role/2", %{access: access} do
    assert Access.require_team_role(access, [:owner, :admin]) == :ok
    assert Access.require_team_role(access, [:viewer]) == {:error, :insufficient_role}
  end

  test "require_unlocked_team/1", %{access: access} do
    assert Access.require_unlocked_team(access) == :ok

    assert Access.require_unlocked_team(put_in(access.team.locked, true)) ==
             {:error, :team_locked}
  end

  test "require_site/1", %{access: access, site: site} do
    assert Access.require_site(access) == {:error, :site_not_found}
    assert Access.require_site(%{access | site: site}) == :ok
  end
end
