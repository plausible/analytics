defmodule Plausible.Operation.ListSitesTest do
  use Plausible.DataCase, async: true

  alias Plausible.Auth.{ApiKey, CredentialContext, Scopes}
  alias Plausible.Operation.{InputSchemaError, ListSites}

  setup :create_user

  test "lists the sites of every team when the context has no team", %{user: user} do
    own_site = new_site(owner: user)
    guest_site = new_site()
    add_guest(guest_site, user: user, role: :viewer)

    assert {:ok, %{sites: sites}} = ListSites.run(context(user), %{})

    assert Enum.map(sites, & &1.domain) == [guest_site.domain, own_site.domain]
  end

  test "lists only the sites of the team in the context", %{user: user} do
    new_site(owner: user)
    team_site = new_site()
    add_member(team_site.team, user: user, role: :viewer)

    assert {:ok, %{sites: [site]}} = ListSites.run(context(user, team_site.team), %{})

    assert site == %{domain: team_site.domain, timezone: team_site.timezone}
  end

  test "returns a page at a time", %{user: user} do
    [_oldest, middle, newest] = for _ <- 1..3, do: new_site(owner: user)

    assert {:ok, %{sites: sites, meta: %{after: cursor, limit: 2}}} =
             ListSites.run(context(user), %{"limit" => 2})

    assert Enum.map(sites, & &1.domain) == [newest.domain, middle.domain]
    assert is_binary(cursor)
  end

  test "refuses a context without the sites scope", %{user: user} do
    assert {:error, :insufficient_scope} = ListSites.run(%{context(user) | scopes: []}, %{})
  end

  test "refuses input that does not match the input schema", %{user: user} do
    assert {:error, %InputSchemaError{code: :failed_schema_validation, message: message}} =
             ListSites.run(context(user), %{"limit" => "10"})

    assert message == "#/limit: Type mismatch. Expected Integer but got String."
  end

  defp context(user, team \\ nil) do
    %{
      CredentialContext.new(%ApiKey{}, user, [Scopes.sites_read()], nil)
      | team: team
    }
  end
end
