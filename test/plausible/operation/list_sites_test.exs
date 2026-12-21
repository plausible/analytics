defmodule Plausible.Operation.ListSitesTest do
  use Plausible.DataCase, async: true
  use Plausible.Teams.Test

  alias Plausible.Auth.CredentialContext
  alias Plausible.Operation.ListSites

  setup do
    user = new_user()
    site = new_site(owner: user)

    {:ok, context} =
      :credential
      |> CredentialContext.new(user, ["sites:read:*"], site.team_id)
      |> CredentialContext.resolve_credential_team()

    {:ok, user: user, site: site, context: context}
  end

  describe "authorize/1" do
    test "needs the scope and a team role, even for a locked team", %{context: context} do
      assert ListSites.authorize(put_in(context.team.locked, true)) == :ok

      assert ListSites.authorize(%{context | scopes: ["stats:read:*"]}) ==
               {:error, :insufficient_scope}

      assert ListSites.authorize(%{context | team_role: :guest}) == {:error, :insufficient_role}
    end
  end

  test "lists only the team's sites", %{user: user} do
    team_site = new_site()
    add_member(team_site.team, user: user, role: :viewer)

    {:ok, context} =
      :credential
      |> CredentialContext.new(user, [], team_site.team.id)
      |> CredentialContext.resolve_credential_team()

    assert ListSites.execute(context, %{}, []) ==
             {:ok,
              %{
                sites: [%{domain: team_site.domain, timezone: team_site.timezone}],
                meta: %{after: nil, before: nil, limit: 100}
              }}
  end

  test "pages through the sites", %{user: user, site: first, context: context} do
    second = new_site(owner: user)

    assert {:ok, %{sites: [%{domain: domain}], meta: %{after: cursor}}} =
             ListSites.execute(context, %{"limit" => 1}, [])

    assert domain == second.domain

    assert {:ok, %{sites: [%{domain: domain}], meta: %{after: nil}}} =
             ListSites.execute(context, %{"limit" => 1, "after" => cursor}, [])

    assert domain == first.domain
  end

  test "validates the input against the input schema", %{context: context} do
    assert ListSites.execute(context, %{"limit" => "10"}, []) ==
             {:error, :failed_schema_validation,
              "#/limit: Type mismatch. Expected Integer but got String."}

    assert ListSites.execute(context, %{"team_id" => "1"}, []) ==
             {:error, :failed_schema_validation,
              "#/team_id: Schema does not allow additional properties."}
  end
end
