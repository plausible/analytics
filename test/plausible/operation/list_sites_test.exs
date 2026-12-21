defmodule Plausible.Operation.ListSitesTest do
  use Plausible.DataCase, async: true

  alias Plausible.Operation
  alias Plausible.Operation.{Context, InputSchemaError, ListSites}

  setup :create_user

  test "lists the sites of every team when the context has no team", %{user: user} do
    own_site = new_site(owner: user)
    guest_site = new_site()
    add_guest(guest_site, user: user, role: :viewer)

    assert {:ok, %{sites: sites}} = Operation.run(ListSites, %Context{user: user}, %{})

    assert Enum.map(sites, & &1.domain) == [guest_site.domain, own_site.domain]
  end

  test "lists only the sites of the team in the context", %{user: user} do
    new_site(owner: user)
    team_site = new_site()
    add_member(team_site.team, user: user, role: :viewer)

    assert {:ok, %{sites: [site]}} =
             Operation.run(ListSites, %Context{user: user, team: team_site.team}, %{})

    assert site == %{domain: team_site.domain, timezone: team_site.timezone}
  end

  test "refuses a team that the user is not a member of", %{user: user} do
    context = %Context{user: user, team: new_site().team}

    assert {:error, :team_not_found} = Operation.run(ListSites, context, %{})
  end

  test "refuses input that does not match the input schema", %{user: user} do
    assert {:error, %InputSchemaError{code: :failed_schema_validation, message: message}} =
             Operation.run(ListSites, %Context{user: user}, %{"limit" => "10"})

    assert message == "#/limit: Type mismatch. Expected Integer but got String."
  end
end
