defmodule Plausible.Operation.LegacyListSitesTest do
  use Plausible.DataCase, async: true
  use Plausible.Teams.Test

  alias Plausible.Auth.CredentialContext
  alias Plausible.Operation.LegacyListSites

  setup do
    user = new_user()
    {:ok, user: user, context: CredentialContext.new(:credential, user, ["sites:read:*"], nil)}
  end

  test "authorize/1 needs the scope", %{context: context} do
    assert LegacyListSites.authorize(context) == :ok

    assert LegacyListSites.authorize(%{context | scopes: ["stats:read:*"]}) ==
             {:error, :insufficient_scope}
  end

  test "lists the user's sites in all teams, including guest sites", %{
    user: user,
    context: context
  } do
    own = new_site(owner: user)
    member = new_site()
    add_member(member.team, user: user, role: :viewer)
    guest = new_site()
    add_guest(guest, user: user, role: :viewer)
    new_site()

    assert {:ok, %{sites: sites, meta: %{limit: 100}}} =
             LegacyListSites.execute(context, %{}, [])

    assert Enum.map(sites, & &1.domain) == [guest.domain, member.domain, own.domain]
  end

  test "validates the input against the input schema", %{context: context} do
    assert LegacyListSites.execute(context, %{"limit" => "10"}, []) ==
             {:error, :failed_schema_validation,
              "#/limit: Type mismatch. Expected Integer but got String."}
  end
end
