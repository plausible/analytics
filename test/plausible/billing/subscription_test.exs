defmodule Plausible.Billing.SubscriptionTest do
  use Plausible.DataCase, async: true
  @moduletag :skip_extra_billing_run
  use Plausible.Teams.Test

  alias Plausible.Billing.PaddleBilling
  alias Plausible.Billing.PaddleClassic
  alias Plausible.Billing.Subscription
  alias Plausible.Teams

  describe "current subscription of a team" do
    test "is the latest Classic subscription when the team has no billing customer" do
      team = new_team()

      insert(:subscription,
        team: team,
        paddle_plan_id: "old",
        inserted_at: ~N[2026-01-01 00:00:00]
      )

      insert(:subscription,
        team: team,
        paddle_plan_id: "new",
        inserted_at: ~N[2026-02-01 00:00:00]
      )

      assert %Subscription{type: :classic, paddle_plan_id: "new"} =
               Teams.with_subscription(team).subscription
    end

    test "is the Billing subscription when the team has a billing customer" do
      team = new_team()
      insert(:subscription, team: team, paddle_plan_id: "classic")
      team = set_billing_customer_id(team, "ctm_1")
      insert(:billing_subscription, team: team, billing_customer_id: "ctm_1", status: :active)

      assert %Subscription{type: :billing, billing_customer_id: "ctm_1", status: :active} =
               Teams.with_subscription(team).subscription
    end
  end

  describe "type of a new subscription of a team" do
    test "is Classic without the billing_subscriptions flag" do
      assert Teams.Billing.new_subscription_type(new_team()) == :classic
    end

    test "is Billing with the billing_subscriptions flag" do
      team = new_team()
      FunWithFlags.enable(:billing_subscriptions, for_actor: team)

      assert Teams.Billing.new_subscription_type(team) == :billing
    end

    for status <- [:active, :past_due, :paused] do
      test "stays Classic for a team with a #{status} Classic subscription, even with the flag" do
        team = new_team()
        insert(:subscription, team: team, status: unquote(status))
        FunWithFlags.enable(:billing_subscriptions, for_actor: team)

        assert Teams.Billing.new_subscription_type(team) == :classic
      end
    end

    test "is Billing with the flag for a team with a deleted Classic subscription" do
      team = new_team()
      insert(:subscription, team: team, status: :deleted)
      FunWithFlags.enable(:billing_subscriptions, for_actor: team)

      assert Teams.Billing.new_subscription_type(team) == :billing
    end

    test "is Billing with the flag for a team whose Classic subscription expired" do
      team = new_team()
      insert(:subscription, team: team, status: :deleted, next_bill_date: ~D[2020-01-01])
      FunWithFlags.enable(:billing_subscriptions, for_actor: team)

      assert Teams.Billing.new_subscription_type(team) == :billing
    end

    test "stays Classic without the flag for a team whose Classic subscription expired" do
      team = new_team()
      insert(:subscription, team: team, status: :deleted, next_bill_date: ~D[2020-01-01])

      assert Teams.Billing.new_subscription_type(team) == :classic
    end

    test "is Billing with the flag for a team on a free or manual Classic plan" do
      for plan_id <- ["free_10k", Plausible.Billing.Subscription.manual_plan_id()] do
        team = new_team()
        insert(:subscription, team: team, paddle_plan_id: plan_id)
        FunWithFlags.enable(:billing_subscriptions, for_actor: team)

        assert Teams.Billing.new_subscription_type(team) == :billing
      end
    end

    test "stays Billing for a team with a Billing subscription, even without the flag" do
      team = new_team() |> set_billing_customer_id("ctm_1")
      insert(:billing_subscription, team: team, billing_customer_id: "ctm_1", status: :deleted)

      assert Teams.Billing.new_subscription_type(team) == :billing
    end
  end

  describe "Teams.delete/1" do
    test "removes every Classic and Billing subscription and event of the team" do
      team = new_team() |> set_billing_customer_id("ctm_1")

      insert(:subscription,
        team: team,
        status: :deleted,
        inserted_at: ~N[2026-01-01 00:00:00]
      )

      insert(:subscription,
        team: team,
        status: :deleted,
        inserted_at: ~N[2026-02-01 00:00:00]
      )

      insert(:billing_subscription, team: team, billing_customer_id: "ctm_1", status: :deleted)

      Repo.insert!(%PaddleBilling.SubscriptionEvent{
        team_id: team.id,
        billing_event_id: "evt_1",
        billing_subscription_id: "sub_1",
        billing_customer_id: "ctm_1",
        billing_product_id: "pro_1",
        billing_price_id: "pri_1",
        next_bill_amount: "10.00",
        next_bill_date: Date.utc_today(),
        currency_code: "EUR",
        status: :active,
        original_event_type: :"subscription.created",
        original_event: %{},
        occurred_at: NaiveDateTime.utc_now()
      })

      assert {:ok, :deleted} = Teams.delete(team)

      refute Repo.exists?(from s in PaddleClassic.Subscription, where: s.team_id == ^team.id)
      refute Repo.exists?(from s in PaddleBilling.Subscription, where: s.team_id == ^team.id)
      refute Repo.exists?(from e in PaddleBilling.SubscriptionEvent, where: e.team_id == ^team.id)
    end
  end

  defp new_team() do
    {:ok, team} = Teams.get_or_create(new_user())
    team
  end

  defp set_billing_customer_id(team, customer_id) do
    team |> Ecto.Changeset.change(billing_customer_id: customer_id) |> Repo.update!()
  end
end
