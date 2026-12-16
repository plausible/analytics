defmodule Plausible.Auth.AccessTest do
  use Plausible.DataCase, async: true
  use Plausible.Teams.Test

  alias Plausible.Auth.Access

  setup do
    user = new_user()
    site = new_site(owner: user)
    {:ok, user: user, site: site, team: site.team}
  end

  defp unbound(user, scopes \\ []), do: Access.new(:credential, user, scopes, nil)
  defp bound(user, team), do: Access.new(:credential, user, [], team.id)

  test "new/4 starts access without a team or site", %{user: user} do
    access = Access.new(:credential, user, ["a"], 1)

    assert %Access{credential: :credential, scopes: ["a"], credential_team_id: 1} = access
    assert access.user == user
    assert access.team == nil
    assert access.team_role == nil
    assert access.site == nil
    assert access.site_role == nil
  end

  describe "resolve_credential_team/1" do
    test "puts the bound team with its subscription and the user's role", %{user: user} do
      team = new_site().team
      add_member(team, user: user, role: :viewer)

      assert {:ok, access} = Access.resolve_credential_team(bound(user, team))
      assert access.team.id == team.id
      refute match?(%Ecto.Association.NotLoaded{}, access.team.subscription)
      assert access.team_role == :viewer
    end

    test "refuses a user who is no longer a member of the bound team", %{user: user} do
      team = new_site().team
      assert Access.resolve_credential_team(bound(user, team)) == {:error, :not_a_member}
    end

    test "keeps a guest role", %{user: user} do
      site = new_site()
      add_guest(site, user: user, role: :viewer)

      assert {:ok, access} = Access.resolve_credential_team(bound(user, site.team))
      assert access.team_role == :guest
    end
  end

  describe "resolve_legacy_credential_team_by_team_id/2" do
    test "leaves the team unset when none is requested", %{user: user} do
      assert {:ok, access} = Access.resolve_legacy_credential_team_by_team_id(unbound(user), nil)
      assert access.team == nil
      assert access.team_role == nil
    end

    test "puts the requested team by identifier", %{user: user, team: team} do
      assert {:ok, access} =
               Access.resolve_legacy_credential_team_by_team_id(unbound(user), team.identifier)

      assert access.team.id == team.id
      refute match?(%Ecto.Association.NotLoaded{}, access.team.subscription)
      assert access.team_role == :owner
    end

    test "puts the requested team by id", %{user: user, team: team} do
      assert {:ok, access} =
               Access.resolve_legacy_credential_team_by_team_id(unbound(user), team.id)

      assert access.team.id == team.id
    end

    test "ignores a malformed requested team", %{user: user} do
      assert {:ok, %Access{team: nil}} =
               Access.resolve_legacy_credential_team_by_team_id(unbound(user), "not-a-uuid")
    end

    test "ignores an unknown requested team", %{user: user} do
      assert {:ok, %Access{team: nil}} =
               Access.resolve_legacy_credential_team_by_team_id(
                 unbound(user),
                 Ecto.UUID.generate()
               )
    end

    test "refuses a requested team the user is not a member of", %{user: user} do
      team = new_site().team

      assert Access.resolve_legacy_credential_team_by_team_id(unbound(user), team.identifier) ==
               {:error, :not_a_member}
    end

    test "keeps a guest role in the requested team", %{user: user} do
      site = new_site()
      add_guest(site, user: user, role: :viewer)

      assert {:ok, access} =
               Access.resolve_legacy_credential_team_by_team_id(
                 unbound(user),
                 site.team.identifier
               )

      assert access.team_role == :guest
    end
  end

  describe "resolve_legacy_credential_team_by_site/3" do
    test "puts the site and its team, which the site shares", %{user: user, site: site} do
      assert {:ok, access} =
               Access.resolve_legacy_credential_team_by_site(unbound(user), site.domain)

      assert access.site.id == site.id
      assert access.team.id == site.team_id
      assert access.site.team == access.team
      refute match?(%Ecto.Association.NotLoaded{}, access.team.subscription)
      assert access.team_role == :owner
      assert access.site_role == :owner
    end

    test "puts a site of any team the user is a member of", %{user: user} do
      site = new_site()
      add_member(site.team, user: user, role: :editor)

      assert {:ok, access} =
               Access.resolve_legacy_credential_team_by_site(unbound(user), site.domain)

      assert access.team.id == site.team_id
      assert access.team_role == :editor
      assert access.site_role == :editor
    end

    test "puts a site the user is a guest of, with the guest role", %{user: user} do
      site = new_site()
      add_guest(site, user: user, role: :editor)

      assert {:ok, access} =
               Access.resolve_legacy_credential_team_by_site(unbound(user), site.domain)

      assert access.team.id == site.team_id
      assert access.team_role == :guest
      assert access.site_role == :editor
    end

    test "does not put a site of the same team the user is not a guest of", %{user: user} do
      site = new_site()
      add_guest(site, user: user, role: :viewer)
      other = new_site(team: site.team)

      assert Access.resolve_legacy_credential_team_by_site(unbound(user), other.domain) ==
               {:error, :site_not_found}
    end

    test "does not put a site the user has no role on", %{user: user} do
      assert Access.resolve_legacy_credential_team_by_site(unbound(user), new_site().domain) ==
               {:error, :site_not_found}
    end

    test "does not put an unknown site", %{user: user} do
      assert Access.resolve_legacy_credential_team_by_site(unbound(user), "unknown.example.com") ==
               {:error, :site_not_found}
    end

    test "puts a site by its previous domain", %{user: user} do
      site = new_site(owner: user, domain_changed_from: "old.example.com")

      assert {:ok, access} =
               Access.resolve_legacy_credential_team_by_site(unbound(user), "old.example.com")

      assert access.site.id == site.id
    end

    test "prefers the site that has the domain now", %{user: user} do
      new_site(owner: user, domain: "new.example.com", domain_changed_from: "example.com")
      current = new_site(owner: user, domain: "example.com")

      assert {:ok, access} =
               Access.resolve_legacy_credential_team_by_site(unbound(user), "example.com")

      assert access.site.id == current.id
    end

    on_ee do
      test "leaves out consolidated views, unless asked", %{user: user, team: team} do
        new_site(owner: user)
        consolidated_view = new_consolidated_view(team)

        assert Access.resolve_legacy_credential_team_by_site(
                 unbound(user),
                 consolidated_view.domain
               ) ==
                 {:error, :site_not_found}

        assert {:ok, access} =
                 Access.resolve_legacy_credential_team_by_site(
                   unbound(user),
                   consolidated_view.domain,
                   include_consolidated?: true
                 )

        assert access.site.id == consolidated_view.id
      end
    end
  end

  describe "put_site/3" do
    defp resolved(user, team) do
      {:ok, access} = Access.resolve_credential_team(bound(user, team))
      access
    end

    test "puts a site of the team, sharing the loaded team", %{user: user, site: site, team: team} do
      access = resolved(user, team)

      assert {:ok, access} = Access.put_site(access, site.domain)
      assert access.site.id == site.id
      assert access.site.team == access.team
      assert access.site_role == :owner
    end

    test "does not put a site of another team the user is a member of", %{
      user: user,
      team: team
    } do
      other = new_site()
      add_member(other.team, user: user, role: :admin)

      assert Access.put_site(resolved(user, team), other.domain) == {:error, :site_not_found}
    end

    test "puts a site by its previous domain", %{user: user, team: team} do
      site = new_site(owner: user, domain_changed_from: "old.example.com")

      assert {:ok, access} = Access.put_site(resolved(user, team), "old.example.com")
      assert access.site.id == site.id
    end

    test "prefers the site that has the domain now", %{user: user, team: team} do
      new_site(owner: user, domain: "new.example.com", domain_changed_from: "example.com")
      current = new_site(owner: user, domain: "example.com")

      assert {:ok, access} = Access.put_site(resolved(user, team), "example.com")
      assert access.site.id == current.id
    end

    test "puts a site the user is a guest of, with the guest role", %{user: user} do
      site = new_site()
      add_guest(site, user: user, role: :viewer)

      assert {:ok, access} = Access.put_site(resolved(user, site.team), site.domain)
      assert access.team_role == :guest
      assert access.site_role == :viewer
    end

    test "does not put a site of the team the user is not a guest of", %{user: user} do
      site = new_site()
      add_guest(site, user: user, role: :viewer)
      other = new_site(team: site.team)

      assert Access.put_site(resolved(user, site.team), other.domain) ==
               {:error, :site_not_found}
    end
  end

  test "each resolve function takes only its kind of credential", %{
    user: user,
    site: site,
    team: team
  } do
    assert_raise FunctionClauseError, fn -> Access.resolve_credential_team(unbound(user)) end

    assert_raise FunctionClauseError, fn ->
      Access.resolve_legacy_credential_team_by_site(bound(user, team), site.domain)
    end

    assert_raise FunctionClauseError, fn ->
      Access.resolve_legacy_credential_team_by_team_id(bound(user, team), team.id)
    end
  end

  test "require_scope/2", %{user: user} do
    access = unbound(user, ["a"])
    assert Access.require_scope(access, "a") == :ok
    assert Access.require_scope(access, "b") == {:error, :insufficient_scope}
  end

  test "require_team_role/2", %{user: user, team: team} do
    {:ok, access} = Access.resolve_credential_team(bound(user, team))
    assert Access.require_team_role(access, [:owner, :admin]) == :ok
    assert Access.require_team_role(access, [:viewer]) == {:error, :insufficient_role}
    assert Access.require_team_role(unbound(user), [:owner]) == {:error, :insufficient_role}
  end

  test "require_unlocked_team/1", %{user: user, team: team} do
    {:ok, access} = Access.resolve_credential_team(bound(user, team))
    assert Access.require_unlocked_team(access) == :ok

    assert Access.require_unlocked_team(put_in(access.team.locked, true)) ==
             {:error, :team_locked}
  end

  test "require_site/1", %{user: user, site: site} do
    assert Access.require_site(unbound(user)) == {:error, :site_not_found}
    {:ok, access} = Access.resolve_legacy_credential_team_by_site(unbound(user), site.domain)
    assert Access.require_site(access) == :ok
  end
end
