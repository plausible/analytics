defmodule Plausible.Operation.QueryStatsTest do
  use Plausible.DataCase, async: true
  use Plausible.Teams.Test

  alias Plausible.Auth.CredentialContext
  alias Plausible.Operation.QueryStats

  setup do
    user = new_user()
    site = new_site(owner: user)

    {:ok, context} =
      :credential
      |> CredentialContext.new(user, ["stats:read:*"], site.team_id)
      |> CredentialContext.resolve_credential_team()

    {:ok, site: site, context: context}
  end

  describe "authorize/1" do
    test "needs the scope, an unlocked team and a site", %{site: site, context: context} do
      assert QueryStats.authorize(context) == {:error, :site_not_found}

      {:ok, context} = CredentialContext.put_site(context, site.domain)
      assert QueryStats.authorize(context) == :ok

      assert QueryStats.authorize(put_in(context.team.locked, true)) == {:error, :team_locked}
    end

    test "checks the scope first", %{site: site, context: context} do
      {:ok, context} = CredentialContext.put_site(context, site.domain)
      context = put_in(context.team.locked, true)

      assert QueryStats.authorize(%{context | scopes: ["sites:read:*"]}) ==
               {:error, :insufficient_scope}
    end
  end

  describe "validate_input/1" do
    test "needs the required properties" do
      assert QueryStats.validate_input(%{}) ==
               {:error, :failed_schema_validation,
                "#: Required properties site_id, metrics, date_range were not present."}
    end

    test "rewords an invalid metric" do
      input = %{
        "site_id" => "example.com",
        "metrics" => ["visitors", "event:name"],
        "date_range" => "all"
      }

      assert QueryStats.validate_input(input) ==
               {:error, :failed_schema_validation, ~s(#/metrics/1: Invalid metric "event:name")}
    end
  end

  test "execute/3 returns an invalid query as an input error", %{site: site, context: context} do
    {:ok, context} = CredentialContext.put_site(context, site.domain)

    assert {:error, :failed_schema_validation, _message} =
             QueryStats.execute(context, %{"site_id" => site.domain}, [])
  end
end
