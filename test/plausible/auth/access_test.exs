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

  describe "put_site/2" do
    test "puts the team's site, sharing the loaded team", %{access: access, site: site} do
      assert {:ok, %Access{site: found}} = Access.put_site(access, site.domain)
      assert found.id == site.id
      assert found.team == access.team
    end

    test "does not find another team's site", %{access: access} do
      other = new_site()
      assert Access.put_site(access, other.domain) == {:error, :site_not_found}
    end

    test "does not find a consolidated view", %{access: access} do
      new_site(owner: access.user)
      cv = new_consolidated_view(access.team)
      assert Access.put_site(access, cv.domain) == {:error, :site_not_found}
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
