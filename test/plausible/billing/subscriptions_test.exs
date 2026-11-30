defmodule Plausible.Billing.SubscriptionsTest do
  use Plausible.DataCase, async: true
  use Plausible.Teams.Test

  alias Plausible.Billing.Subscriptions
  alias Plausible.Teams

  @moduletag :skip_extra_billing_run

  describe "cancel_url/1,update_url/1" do
    test "returns field contents for Classic subscription" do
      team = new_site().team

      insert(:subscription,
        team: team,
        update_url: "https://example.com/update",
        cancel_url: "https://example.com/cancel"
      )

      subscription = Teams.Billing.get_subscription(team)

      assert Subscriptions.update_url(subscription) == "https://example.com/update"
      assert Subscriptions.cancel_url(subscription) == "https://example.com/cancel"
    end

    test "returns nil for Classic subscription when fields not set" do
      team = new_site().team

      insert(:subscription, team: team, update_url: nil, cancel_url: nil)

      subscription = Teams.Billing.get_subscription(team)

      assert is_nil(Subscriptions.update_url(subscription))
      assert is_nil(Subscriptions.cancel_url(subscription))
    end

    test "returns redirect URLs for Billing subscription" do
      team = new_site().team
      insert(:billing_subscription, team: team)

      subscription = Teams.Billing.get_subscription(team)

      assert Subscriptions.update_url(subscription) ==
               ~p"/billing/portal/update_subscription_payment_method"

      assert Subscriptions.cancel_url(subscription) == ~p"/billing/portal/cancel_subscription"
    end
  end
end
