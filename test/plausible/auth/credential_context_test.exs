defmodule Plausible.Auth.CredentialContextTest do
  use Plausible.DataCase, async: true
  use Plausible.Teams.Test

  alias Plausible.Auth.CredentialContext

  setup do
    user = new_user()
    site = new_site(owner: user)
    {:ok, user: user, site: site, team: site.team}
  end

  defp unbound(user, scopes \\ []), do: CredentialContext.new(:credential, user, scopes, nil)
  defp bound(user, team), do: CredentialContext.new(:credential, user, [], team.id)

  test "new/4 starts a credential context without a team or site", %{user: user} do
    credential_context = CredentialContext.new(:credential, user, ["a"], 1)

    assert %CredentialContext{credential: :credential, scopes: ["a"], credential_team_id: 1} =
             credential_context

    assert credential_context.user == user
    assert credential_context.team == nil
    assert credential_context.team_role == nil
    assert credential_context.site == nil
    assert credential_context.site_role == nil
  end

  describe "resolve_credential_team/1" do
    test "puts the bound team with its subscription and the user's role", %{user: user} do
      team = new_site().team
      add_member(team, user: user, role: :viewer)

      assert {:ok, credential_context} =
               CredentialContext.resolve_credential_team(bound(user, team))

      assert credential_context.team.id == team.id
      refute match?(%Ecto.Association.NotLoaded{}, credential_context.team.subscription)
      assert credential_context.team_role == :viewer
    end

    test "refuses a user who is no longer a member of the bound team", %{user: user} do
      team = new_site().team

      assert CredentialContext.resolve_credential_team(bound(user, team)) ==
               {:error, :not_a_member}
    end

    test "keeps a guest role", %{user: user} do
      site = new_site()
      add_guest(site, user: user, role: :viewer)

      assert {:ok, credential_context} =
               CredentialContext.resolve_credential_team(bound(user, site.team))

      assert credential_context.team_role == :guest
    end
  end

  describe "resolve_legacy_credential_team_by_team_id/2" do
    test "leaves the team unset when none is requested", %{user: user} do
      assert {:ok, credential_context} =
               CredentialContext.resolve_legacy_credential_team_by_team_id(unbound(user), nil)

      assert credential_context.team == nil
      assert credential_context.team_role == nil
    end

    test "puts the requested team by identifier", %{user: user, team: team} do
      assert {:ok, credential_context} =
               CredentialContext.resolve_legacy_credential_team_by_team_id(
                 unbound(user),
                 team.identifier
               )

      assert credential_context.team.id == team.id
      refute match?(%Ecto.Association.NotLoaded{}, credential_context.team.subscription)
      assert credential_context.team_role == :owner
    end

    test "puts the requested team by id", %{user: user, team: team} do
      assert {:ok, credential_context} =
               CredentialContext.resolve_legacy_credential_team_by_team_id(unbound(user), team.id)

      assert credential_context.team.id == team.id
    end

    test "ignores a malformed requested team", %{user: user} do
      assert {:ok, %CredentialContext{team: nil}} =
               CredentialContext.resolve_legacy_credential_team_by_team_id(
                 unbound(user),
                 "not-a-uuid"
               )
    end

    test "ignores an unknown requested team", %{user: user} do
      assert {:ok, %CredentialContext{team: nil}} =
               CredentialContext.resolve_legacy_credential_team_by_team_id(
                 unbound(user),
                 Ecto.UUID.generate()
               )
    end

    test "refuses a requested team the user is not a member of", %{user: user} do
      team = new_site().team

      assert CredentialContext.resolve_legacy_credential_team_by_team_id(
               unbound(user),
               team.identifier
             ) ==
               {:error, :not_a_member}
    end

    test "keeps a guest role in the requested team", %{user: user} do
      site = new_site()
      add_guest(site, user: user, role: :viewer)

      assert {:ok, credential_context} =
               CredentialContext.resolve_legacy_credential_team_by_team_id(
                 unbound(user),
                 site.team.identifier
               )

      assert credential_context.team_role == :guest
    end
  end

  describe "resolve_legacy_credential_team_by_site/3" do
    test "puts the site and its team, which the site shares", %{user: user, site: site} do
      assert {:ok, credential_context} =
               CredentialContext.resolve_legacy_credential_team_by_site(
                 unbound(user),
                 site.domain
               )

      assert credential_context.site.id == site.id
      assert credential_context.team.id == site.team_id
      assert credential_context.site.team == credential_context.team
      refute match?(%Ecto.Association.NotLoaded{}, credential_context.team.subscription)
      assert credential_context.team_role == :owner
      assert credential_context.site_role == :owner
    end

    test "puts a site of any team the user is a member of", %{user: user} do
      site = new_site()
      add_member(site.team, user: user, role: :editor)

      assert {:ok, credential_context} =
               CredentialContext.resolve_legacy_credential_team_by_site(
                 unbound(user),
                 site.domain
               )

      assert credential_context.team.id == site.team_id
      assert credential_context.team_role == :editor
      assert credential_context.site_role == :editor
    end

    test "puts a site the user is a guest of, with the guest role", %{user: user} do
      site = new_site()
      add_guest(site, user: user, role: :editor)

      assert {:ok, credential_context} =
               CredentialContext.resolve_legacy_credential_team_by_site(
                 unbound(user),
                 site.domain
               )

      assert credential_context.team.id == site.team_id
      assert credential_context.team_role == :guest
      assert credential_context.site_role == :editor
    end

    test "does not put a site of the same team the user is not a guest of", %{user: user} do
      site = new_site()
      add_guest(site, user: user, role: :viewer)
      other = new_site(team: site.team)

      assert CredentialContext.resolve_legacy_credential_team_by_site(unbound(user), other.domain) ==
               {:error, :site_not_found}
    end

    test "does not put a site the user has no role on", %{user: user} do
      assert CredentialContext.resolve_legacy_credential_team_by_site(
               unbound(user),
               new_site().domain
             ) ==
               {:error, :site_not_found}
    end

    test "does not put an unknown site", %{user: user} do
      assert CredentialContext.resolve_legacy_credential_team_by_site(
               unbound(user),
               "unknown.example.com"
             ) ==
               {:error, :site_not_found}
    end

    test "puts a site by its previous domain", %{user: user} do
      site = new_site(owner: user, domain_changed_from: "old.example.com")

      assert {:ok, credential_context} =
               CredentialContext.resolve_legacy_credential_team_by_site(
                 unbound(user),
                 "old.example.com"
               )

      assert credential_context.site.id == site.id
    end

    test "prefers the site that has the domain now", %{user: user} do
      new_site(owner: user, domain: "new.example.com", domain_changed_from: "example.com")
      current = new_site(owner: user, domain: "example.com")

      assert {:ok, credential_context} =
               CredentialContext.resolve_legacy_credential_team_by_site(
                 unbound(user),
                 "example.com"
               )

      assert credential_context.site.id == current.id
    end

    on_ee do
      test "leaves out consolidated views, unless asked", %{user: user, team: team} do
        new_site(owner: user)
        consolidated_view = new_consolidated_view(team)

        assert CredentialContext.resolve_legacy_credential_team_by_site(
                 unbound(user),
                 consolidated_view.domain
               ) ==
                 {:error, :site_not_found}

        assert {:ok, credential_context} =
                 CredentialContext.resolve_legacy_credential_team_by_site(
                   unbound(user),
                   consolidated_view.domain,
                   include_consolidated?: true
                 )

        assert credential_context.site.id == consolidated_view.id
      end
    end
  end

  describe "put_site/3" do
    defp resolved(user, team) do
      {:ok, credential_context} = CredentialContext.resolve_credential_team(bound(user, team))
      credential_context
    end

    test "puts a site of the team, sharing the loaded team", %{user: user, site: site, team: team} do
      credential_context = resolved(user, team)

      assert {:ok, credential_context} =
               CredentialContext.put_site(credential_context, site.domain)

      assert credential_context.site.id == site.id
      assert credential_context.site.team == credential_context.team
      assert credential_context.site_role == :owner
    end

    test "does not put a site of another team the user is a member of", %{
      user: user,
      team: team
    } do
      other = new_site()
      add_member(other.team, user: user, role: :admin)

      assert CredentialContext.put_site(resolved(user, team), other.domain) ==
               {:error, :site_not_found}
    end

    test "puts a site by its previous domain", %{user: user, team: team} do
      site = new_site(owner: user, domain_changed_from: "old.example.com")

      assert {:ok, credential_context} =
               CredentialContext.put_site(resolved(user, team), "old.example.com")

      assert credential_context.site.id == site.id
    end

    test "prefers the site that has the domain now", %{user: user, team: team} do
      new_site(owner: user, domain: "new.example.com", domain_changed_from: "example.com")
      current = new_site(owner: user, domain: "example.com")

      assert {:ok, credential_context} =
               CredentialContext.put_site(resolved(user, team), "example.com")

      assert credential_context.site.id == current.id
    end

    test "puts a site the user is a guest of, with the guest role", %{user: user} do
      site = new_site()
      add_guest(site, user: user, role: :viewer)

      assert {:ok, credential_context} =
               CredentialContext.put_site(resolved(user, site.team), site.domain)

      assert credential_context.team_role == :guest
      assert credential_context.site_role == :viewer
    end

    test "does not put a site of the team the user is not a guest of", %{user: user} do
      site = new_site()
      add_guest(site, user: user, role: :viewer)
      other = new_site(team: site.team)

      assert CredentialContext.put_site(resolved(user, site.team), other.domain) ==
               {:error, :site_not_found}
    end
  end

  test "each resolve function takes only its kind of credential", %{
    user: user,
    site: site,
    team: team
  } do
    assert_raise FunctionClauseError, fn ->
      CredentialContext.resolve_credential_team(unbound(user))
    end

    assert_raise FunctionClauseError, fn ->
      CredentialContext.resolve_legacy_credential_team_by_site(bound(user, team), site.domain)
    end

    assert_raise FunctionClauseError, fn ->
      CredentialContext.resolve_legacy_credential_team_by_team_id(bound(user, team), team.id)
    end
  end

  test "require_scope/2", %{user: user} do
    credential_context = unbound(user, ["a"])
    assert CredentialContext.require_scope(credential_context, "a") == :ok

    assert CredentialContext.require_scope(credential_context, "b") ==
             {:error, :insufficient_scope}
  end

  test "require_team_role/2", %{user: user, team: team} do
    {:ok, credential_context} = CredentialContext.resolve_credential_team(bound(user, team))
    assert CredentialContext.require_team_role(credential_context, [:owner, :admin]) == :ok

    assert CredentialContext.require_team_role(credential_context, [:viewer]) ==
             {:error, :insufficient_role}

    assert CredentialContext.require_team_role(unbound(user), [:owner]) ==
             {:error, :insufficient_role}
  end

  test "require_site_role/2 uses a guest's role on the site", %{user: user} do
    site = new_site()
    add_guest(site, user: user, role: :viewer)

    {:ok, credential_context} =
      CredentialContext.resolve_legacy_credential_team_by_site(unbound(user), site.domain)

    assert CredentialContext.require_site_role(credential_context, [:viewer]) == :ok

    assert CredentialContext.require_site_role(credential_context, [:owner, :editor]) ==
             {:error, :insufficient_role}
  end

  test "require_unlocked_team/1", %{user: user, team: team} do
    {:ok, credential_context} = CredentialContext.resolve_credential_team(bound(user, team))
    assert CredentialContext.require_unlocked_team(credential_context) == :ok

    assert CredentialContext.require_unlocked_team(put_in(credential_context.team.locked, true)) ==
             {:error, :team_locked}
  end

  test "require_site/1", %{user: user, site: site} do
    assert CredentialContext.require_site(unbound(user)) == {:error, :site_not_found}

    {:ok, credential_context} =
      CredentialContext.resolve_legacy_credential_team_by_site(unbound(user), site.domain)

    assert CredentialContext.require_site(credential_context) == :ok
  end
end
