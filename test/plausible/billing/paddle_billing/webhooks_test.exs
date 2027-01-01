defmodule Plausible.Billing.PaddleBilling.WebhooksTest do
  use Plausible.DataCase, async: false
  use Plausible.Teams.Test
  use Bamboo.Test, shared: true

  @moduletag :ee_only

  import Plausible.Billing.PaddleBilling.WebhookFixtures

  require Plausible.Billing.Subscription.Status

  alias Plausible.Billing.PaddleBilling.{SubscriptionEvent, WebhookFailure, Webhooks}
  alias Plausible.Billing.Plans
  alias Plausible.Billing.Subscription.Status

  alias Plausible.Teams

  @subscription_id "sub_01hv8x29kz0t586xy6zn1a62ny"
  @customer_id "ctm_01hv6y1jedq4p1n0yqn5ba3ky4"

  setup do
    user = new_user()
    {:ok, team} = Teams.get_or_create(user)
    {:ok, user: user, team: team}
  end

  describe "subscription.created" do
    test "stores the subscription for the team from custom data", %{team: team} do
      assert {:ok, :applied} = created(team)

      assert %{type: :billing} = subscription = Teams.with_subscription(team).subscription

      assert subscription.billing_subscription_id == @subscription_id
      assert subscription.billing_customer_id == @customer_id
      assert subscription.billing_product_id == "pro_01gsz4t5hdjse780zja8vvr7jg"
      assert subscription.billing_price_id == "pri_01gsz8x8sawmvhz1pv30nge1ke"
      assert subscription.status == Status.active()
      assert subscription.currency_code == "USD"
      assert subscription.next_bill_amount == "30.00"
      assert subscription.next_bill_date == ~D[2026-12-10]
      assert subscription.last_bill_date == ~D[2026-11-10]
    end

    test "recognises a subscription paid by invoice as manual", %{team: team} do
      assert {:ok, :applied} = created(team, collection_mode: "manual")

      subscription = Teams.with_subscription(team).subscription
      assert subscription.collection_mode == :manual
      assert Plausible.Billing.Subscription.manual_subscription?(subscription)
    end

    test "doesn't treat a subscription paid at checkout as manual", %{team: team} do
      assert {:ok, :applied} = created(team)

      subscription = Teams.with_subscription(team).subscription
      assert subscription.collection_mode == :automatic
      refute Plausible.Billing.Subscription.manual_subscription?(subscription)
    end

    @tag :skip_extra_billing_run
    test "makes the team's current subscription the Billing one", %{team: team} do
      insert(:subscription, team: team, paddle_plan_id: "classic-plan")

      assert Teams.with_subscription(team).subscription.type == :classic

      created(team)

      team = Teams.with_subscription(Repo.reload!(team))
      assert team.billing_customer_id == @customer_id
      assert team.subscription.type == :billing
      assert team.subscription.billing_subscription_id == @subscription_id
    end

    test "creates a personal team for the user given in custom data" do
      user = new_user()

      event =
        subscription_event("subscription.created",
          data: %{custom_data: %{"user_id" => user.id, "team_id" => 0}}
        )

      assert {:ok, :applied} = Webhooks.subscription_created(event)

      assert {:ok, personal_team} = Teams.get_by_owner(user)
      assert personal_team.billing_customer_id == @customer_id

      assert Teams.with_subscription(personal_team).subscription.billing_subscription_id ==
               @subscription_id
    end

    test "accepts ids sent as strings", %{team: team} do
      event =
        subscription_event("subscription.created",
          data: %{custom_data: %{"team_id" => "#{team.id}"}}
        )

      assert {:ok, :applied} = Webhooks.subscription_created(event)
    end

    test "lets the team accept traffic until after the next bill date", %{team: team} do
      created(team)

      assert Repo.reload!(team).accept_traffic_until ==
               Date.shift(~D[2026-12-10],
                 day: Teams.Team.subscription_accept_traffic_until_offset_days()
               )
    end

    test "removes the grace period", %{team: team} do
      Teams.start_grace_period(team)
      assert Repo.reload!(team).grace_period

      created(team)

      refute Repo.reload!(team).grace_period
    end

    test "records the event with its payload", %{team: team} do
      event = subscription_event("subscription.created", data: %{custom_data: custom_data(team)})
      assert {:ok, :applied} = Webhooks.subscription_created(event)

      assert %SubscriptionEvent{} =
               stored = Repo.get_by!(SubscriptionEvent, billing_event_id: event["event_id"])

      assert stored.team_id == team.id
      assert stored.original_event_type == :"subscription.created"
      assert stored.original_event == event
      assert stored.occurred_at == ~N[2026-11-10 10:00:00.000000]
      assert stored.status == Status.active()
    end

    test "replaces the cancelled subscription of the team", %{team: team} do
      created(team)
      updated(scheduled_change: %{"action" => "cancel", "effective_at" => "2026-12-10T10:00:00Z"})

      assert {:ok, :applied} = created(team, id: "sub_second", customer_id: "ctm_second")

      assert %{billing_subscription_id: "sub_second", billing_customer_id: "ctm_second"} =
               Teams.with_subscription(team).subscription

      assert Repo.reload!(team).billing_customer_id == "ctm_second"
    end

    test "takes the interval from the price's billing cycle", %{team: team} do
      yearly = %{
        "id" => "pri_1",
        "product_id" => "pro_1",
        "unit_price" => %{"amount" => "3000", "currency_code" => "USD"},
        "billing_cycle" => %{"interval" => "year", "frequency" => 1}
      }

      created(team, items: [item(%{"price" => yearly})])

      subscription = Teams.with_subscription(team).subscription
      assert Plans.subscription_interval(subscription) == "yearly"
    end

    test "unlocks a locked team", %{team: team} do
      insert(:enterprise_plan,
        team: team,
        billing_product_id: "pro_ent",
        billing_price_id: "pri_ent"
      )

      team |> Ecto.Changeset.change(locked: true) |> Repo.update!()

      assert {:ok, :applied} = created(team, items: [item(%{"price" => price("pro_ent")})])

      refute Repo.reload!(team).locked
    end

    test "sets the API request limit from the enterprise plan", %{team: team} do
      insert(:enterprise_plan,
        team: team,
        billing_product_id: "pro_ent",
        billing_price_id: "pri_ent",
        hourly_api_request_limit: 5000
      )

      assert {:ok, :applied} = created(team, items: [item(%{"price" => price("pro_ent")})])

      assert Repo.reload!(team).hourly_api_request_limit == 5000
    end

    test "rejects a billing cycle that is neither monthly nor yearly", %{team: team} do
      weekly = %{
        "id" => "pri_1",
        "product_id" => "pro_1",
        "unit_price" => %{"amount" => "3000", "currency_code" => "USD"},
        "billing_cycle" => %{"interval" => "week", "frequency" => 1}
      }

      assert {:error, {:unsupported_billing_cycle, _}} =
               created(team, items: [item(%{"price" => weekly})])
    end

    test "takes the amount from the override in the subscription's currency", %{team: team} do
      price = %{
        "id" => "pri_1",
        "product_id" => "pro_1",
        "unit_price" => %{"amount" => "3000", "currency_code" => "USD"},
        "unit_price_overrides" => [
          %{
            "country_codes" => ["DE"],
            "unit_price" => %{"amount" => "2750", "currency_code" => "EUR"}
          }
        ],
        "billing_cycle" => %{"interval" => "month", "frequency" => 1}
      }

      created(team, currency_code: "EUR", items: [item(%{"price" => price})])

      assert Teams.with_subscription(team).subscription.next_bill_amount == "27.50"
    end

    test "respects currencies without minor units and the item quantity", %{team: team} do
      price = %{
        "id" => "pri_1",
        "product_id" => "pro_1",
        "unit_price" => %{"amount" => "3000", "currency_code" => "JPY"},
        "billing_cycle" => %{"interval" => "month", "frequency" => 1}
      }

      created(team, currency_code: "JPY", items: [item(%{"price" => price, "quantity" => 2})])

      assert Teams.with_subscription(team).subscription.next_bill_amount == "6000"
    end

    test "ignores a duplicate delivery", %{team: team} do
      event = subscription_event("subscription.created", data: %{custom_data: custom_data(team)})

      assert {:ok, :applied} = Webhooks.subscription_created(event)
      assert {:ok, :duplicate} = Webhooks.subscription_created(event)

      assert Repo.aggregate(SubscriptionEvent, :count) == 1
      assert %{type: :billing} = Teams.with_subscription(team).subscription
    end

    test "does not create another personal team for a duplicate delivery", %{user: user} do
      event =
        subscription_event("subscription.created", data: %{custom_data: %{"user_id" => user.id}})

      assert {:ok, :applied} = Webhooks.subscription_created(event)
      teams_before = Repo.aggregate(Teams.Team, :count)

      assert {:ok, :duplicate} = Webhooks.subscription_created(event)
      assert Repo.aggregate(Teams.Team, :count) == teams_before
    end

    test "stores a scheduled cancellation as deleted until it takes effect", %{team: team} do
      created(team,
        scheduled_change: %{"action" => "cancel", "effective_at" => "2026-12-10T10:00:00Z"}
      )

      subscription = Teams.with_subscription(team).subscription
      assert subscription.status == Status.deleted()
      assert subscription.next_bill_date == ~D[2026-12-10]
    end

    test "rejects missing or unusable custom data" do
      for custom_data <- [nil, %{}, %{"team_id" => 0, "user_id" => 0}, %{"team_id" => "abc"}] do
        event = subscription_event("subscription.created", data: %{custom_data: custom_data})
        assert {:error, :invalid_custom_data} = Webhooks.subscription_created(event)
      end

      assert Repo.aggregate(Plausible.Billing.Subscription, :count) == 0
      assert Repo.aggregate(SubscriptionEvent, :count) == 0
    end

    test "keeps a failed event for inspection, without applying it" do
      event = subscription_event("subscription.created", data: %{custom_data: nil})

      assert {:error, :invalid_custom_data} = Webhooks.subscription_created(event)

      assert [failure] = Repo.all(WebhookFailure)
      assert failure.billing_event_id == event["event_id"]
      assert failure.event_type == "subscription.created"
      assert failure.payload == event
      assert failure.error == ":invalid_custom_data"
      assert Repo.aggregate(SubscriptionEvent, :count) == 0
    end

    test "keeps a malformed event that has no event id" do
      assert {:error, :invalid_event} = Webhooks.subscription_created(%{"foo" => "bar"})

      assert [%{billing_event_id: nil, payload: %{"foo" => "bar"}}] = Repo.all(WebhookFailure)
    end

    test "keeps nothing for applied events and duplicates", %{team: team} do
      event = subscription_event("subscription.created", data: %{custom_data: custom_data(team)})

      assert {:ok, :applied} = Webhooks.subscription_created(event)
      assert {:ok, :duplicate} = Webhooks.subscription_created(event)

      assert Repo.aggregate(WebhookFailure, :count) == 0
    end

    test "rejects unknown teams and users" do
      for custom_data <- [%{"team_id" => 999_999}, %{"user_id" => 999_999}] do
        event = subscription_event("subscription.created", data: %{custom_data: custom_data})
        assert {:error, error} = Webhooks.subscription_created(event)
        assert error in [:team_not_found, :user_not_found]
      end

      assert Repo.aggregate(Plausible.Billing.Subscription, :count) == 0
    end

    test "rejects unsupported statuses without storing anything", %{team: team} do
      assert {:error, {:unsupported_status, "trialing"}} = created(team, status: "trialing")

      refute Teams.with_subscription(team).subscription
      assert Repo.aggregate(SubscriptionEvent, :count) == 0
    end

    test "rejects malformed events" do
      assert {:error, :invalid_event} = Webhooks.subscription_created(%{"event_id" => "evt_1"})

      assert {:error, :invalid_event} =
               Webhooks.subscription_created(
                 subscription_event("subscription.created", data: %{items: []})
               )
    end
  end

  describe "subscription.updated" do
    setup %{team: team} do
      created(team)
      :ok
    end

    test "follows a change of the collection mode", %{team: team} do
      assert {:ok, :applied} = updated(collection_mode: "manual")

      assert Plausible.Billing.Subscription.manual_subscription?(
               Teams.with_subscription(team).subscription
             )
    end

    test "updates the subscription", %{team: team} do
      price = %{
        "id" => "pri_other",
        "product_id" => "pro_other",
        "unit_price" => %{"amount" => "9000", "currency_code" => "USD"},
        "billing_cycle" => %{"interval" => "year", "frequency" => 1}
      }

      assert {:ok, :applied} =
               updated(
                 items: [item(%{"price" => price})],
                 next_billed_at: "2027-11-10T10:00:00.000000Z",
                 current_billing_period: %{
                   "starts_at" => "2026-11-10T10:00:00.000000Z",
                   "ends_at" => "2027-11-10T10:00:00.000000Z"
                 }
               )

      subscription = Teams.with_subscription(team).subscription
      assert subscription.billing_price_id == "pri_other"
      assert subscription.billing_product_id == "pro_other"
      assert subscription.next_bill_amount == "90.00"
      assert subscription.next_bill_date == ~D[2027-11-10]
      assert subscription.last_bill_date == ~D[2026-11-10]
      assert Plans.subscription_interval(subscription) == "yearly"
    end

    test "moves accept_traffic_until along with the next bill date", %{team: team} do
      updated(next_billed_at: "2027-01-10T10:00:00.000000Z")

      assert Repo.reload!(team).accept_traffic_until ==
               Date.shift(~D[2027-01-10],
                 day: Teams.Team.subscription_accept_traffic_until_offset_days()
               )
    end

    for {paddle_status, status} <- [past_due: Status.past_due(), paused: Status.paused()] do
      test "maps #{paddle_status} to #{status}", %{team: team} do
        assert {:ok, :applied} = updated(status: unquote(to_string(paddle_status)))

        assert Teams.with_subscription(team).subscription.status == unquote(status)
      end
    end

    test "a scheduled cancellation keeps access until it takes effect and emails the team",
         %{user: user, team: team} do
      billing_member = new_user()
      add_member(team, user: billing_member, role: :billing)

      assert {:ok, :applied} =
               updated(
                 occurred_at: "2026-11-11T10:00:00.000000Z",
                 scheduled_change: %{
                   "action" => "cancel",
                   "effective_at" => "2026-12-10T10:00:00Z"
                 }
               )

      subscription = Teams.with_subscription(team).subscription
      assert subscription.status == Status.deleted()
      assert subscription.next_bill_date == ~D[2026-12-10]

      for recipient <- [user, billing_member] do
        assert_email_delivered_with(
          to: [nil: recipient.email],
          subject: "Where did Plausible fall short?"
        )
      end
    end

    test "emails about a cancellation only once", %{team: team} do
      cancel = %{"action" => "cancel", "effective_at" => "2026-12-10T10:00:00Z"}

      updated(occurred_at: "2026-11-11T10:00:00.000000Z", scheduled_change: cancel)
      assert_email_delivered_with(subject: "Where did Plausible fall short?")

      updated(occurred_at: "2026-11-12T10:00:00.000000Z", scheduled_change: cancel)
      refute_email_delivered_with(subject: "Where did Plausible fall short?")

      assert Teams.with_subscription(team).subscription.status == Status.deleted()
    end

    test "clearing the scheduled cancellation brings the subscription back to active", %{
      team: team
    } do
      cancel = %{"action" => "cancel", "effective_at" => "2026-12-10T10:00:00Z"}
      updated(occurred_at: "2026-11-11T10:00:00.000000Z", scheduled_change: cancel)

      updated(occurred_at: "2026-11-12T10:00:00.000000Z", scheduled_change: nil)

      subscription = Teams.with_subscription(team).subscription
      assert subscription.status == Status.active()
      assert subscription.next_bill_date == ~D[2026-12-10]
    end

    test "treats a scheduled pause as still active", %{team: team} do
      updated(scheduled_change: %{"action" => "pause", "effective_at" => "2026-12-10T10:00:00Z"})

      assert Teams.with_subscription(team).subscription.status == Status.active()
    end

    test "keeps a subscription deleted, valid until the date, once a scheduled cancellation takes effect",
         %{team: team} do
      cancel = %{"action" => "cancel", "effective_at" => "2026-12-10T10:00:00Z"}
      updated(occurred_at: "2026-11-11T10:00:00.000000Z", scheduled_change: cancel)

      assert {:ok, :applied} =
               updated(
                 occurred_at: "2026-12-10T10:00:05.000000Z",
                 status: "canceled",
                 next_billed_at: nil,
                 current_billing_period: nil,
                 scheduled_change: nil,
                 canceled_at: "2026-12-10T10:00:00.000000Z"
               )

      subscription = Teams.with_subscription(team).subscription
      assert subscription.status == Status.deleted()
      assert subscription.next_bill_date == ~D[2026-12-10]

      event = Repo.one!(from e in SubscriptionEvent, order_by: [desc: e.id], limit: 1)
      assert event.status == Status.deleted()
    end

    test "treats an immediate cancellation as deleted, valid until the cancellation date", %{
      team: team
    } do
      assert {:ok, :applied} =
               updated(
                 status: "canceled",
                 next_billed_at: nil,
                 current_billing_period: nil,
                 canceled_at: "2026-11-20T08:00:00.000000Z"
               )

      subscription = Teams.with_subscription(team).subscription
      assert subscription.status == Status.deleted()
      assert subscription.next_bill_date == ~D[2026-11-20]
    end

    test "locks a team with sites once the paid period is over", %{user: user, team: team} do
      team
      |> Ecto.Changeset.change(trial_expiry_date: Date.shift(Date.utc_today(), day: -10))
      |> Repo.update!()

      new_site(owner: user)

      assert {:ok, :applied} =
               updated(
                 occurred_at: "2026-11-11T10:00:00.000000Z",
                 status: "canceled",
                 next_billed_at: nil,
                 current_billing_period: nil,
                 canceled_at: "2026-11-11T10:00:00.000000Z"
               )

      assert Repo.reload!(team).locked
    end

    test "falls back to the event date when a paused subscription has no dates", %{team: team} do
      updated(
        status: "paused",
        next_billed_at: nil,
        current_billing_period: nil,
        occurred_at: "2026-11-15T10:00:00.000000Z"
      )

      assert Teams.with_subscription(team).subscription.next_bill_date == ~D[2026-11-15]
    end

    test "records but does not apply an event older than one already seen", %{team: team} do
      updated(occurred_at: "2026-11-12T10:00:00.000000Z", status: "past_due")

      assert {:ok, :stale} = updated(occurred_at: "2026-11-11T10:00:00.000000Z", status: "active")

      assert Teams.with_subscription(team).subscription.status == Status.past_due()
      assert Repo.aggregate(SubscriptionEvent, :count) == 3
    end

    test "ignores a duplicate delivery" do
      event = subscription_event("subscription.updated", data: %{status: "past_due"})

      assert {:ok, :applied} = Webhooks.subscription_updated(event)
      assert {:ok, :duplicate} = Webhooks.subscription_updated(event)

      assert Repo.aggregate(SubscriptionEvent, :count) == 2
    end

    test "fails for an unknown subscription and stores nothing, so that Paddle's retry can succeed" do
      events_before = Repo.aggregate(SubscriptionEvent, :count)
      event = subscription_event("subscription.updated", data: %{id: "sub_unknown"})

      assert {:error, :subscription_not_found} = Webhooks.subscription_updated(event)
      assert Repo.aggregate(SubscriptionEvent, :count) == events_before
    end
  end

  defp price(product_id) do
    %{
      "id" => "pri_ent",
      "product_id" => product_id,
      "unit_price" => %{"amount" => "3000", "currency_code" => "USD"},
      "billing_cycle" => %{"interval" => "month", "frequency" => 1}
    }
  end

  describe "illegal transitions" do
    setup do
      Plausible.Test.Support.Sentry.setup(self())
      :ok
    end

    test "a created event doesn't replace a live subscription of the team" do
      for status <- ~w(active past_due paused) do
        {:ok, team} = Teams.get_or_create(new_user())

        assert {:ok, :applied} = created(team, id: "sub_#{status}", status: status)
        assert {:ok, :rejected} = created(team, id: "sub_second_#{status}")

        assert Teams.with_subscription(team).subscription.billing_subscription_id ==
                 "sub_#{status}"

        refute Repo.exists?(
                 from e in SubscriptionEvent,
                   where: e.billing_subscription_id == ^"sub_second_#{status}"
               )
      end

      failures = Repo.all(WebhookFailure)
      assert length(failures) == 3
      assert Enum.all?(failures, &(&1.error =~ inspect(:overwrites_live_subscription)))
      assert length(Sentry.Test.pop_sentry_reports()) == 3
    end

    test "a rejected event leaves the team untouched", %{team: team} do
      created(team)
      team = Repo.reload!(team)

      assert {:ok, :rejected} =
               created(team,
                 id: "sub_second",
                 customer_id: "ctm_second",
                 next_billed_at: "2027-12-10T10:00:00.000000Z"
               )

      assert Repo.reload!(team) == team
      assert team.billing_customer_id == @customer_id
    end

    test "a created event replaces a cancelled subscription of the team", %{team: team} do
      replace_with_second_subscription(team)

      assert %{billing_subscription_id: "sub_second", status: Status.active()} =
               Teams.with_subscription(team).subscription

      assert [] = Sentry.Test.pop_sentry_reports()
    end

    test "the cancellation of a replaced subscription is only recorded", %{team: team} do
      replace_with_second_subscription(team)

      assert {:ok, :recorded} =
               updated(
                 occurred_at: "2026-12-10T10:00:05.000000Z",
                 status: "canceled",
                 next_billed_at: nil,
                 current_billing_period: nil,
                 scheduled_change: nil,
                 canceled_at: "2026-12-10T10:00:00.000000Z"
               )

      assert %{billing_subscription_id: "sub_second", status: Status.active()} =
               Teams.with_subscription(team).subscription

      assert Repo.exists?(
               from e in SubscriptionEvent,
                 where: e.billing_subscription_id == @subscription_id,
                 where: e.occurred_at == ^~N[2026-12-10 10:00:05.000000]
             )

      refute Repo.exists?(WebhookFailure)
      assert [] = Sentry.Test.pop_sentry_reports()
    end

    test "a replaced subscription can't come back to life", %{team: team} do
      replace_with_second_subscription(team)

      assert {:ok, :rejected} =
               updated(occurred_at: "2026-11-12T10:00:00.000000Z", scheduled_change: nil)

      assert %{billing_subscription_id: "sub_second", status: Status.active()} =
               Teams.with_subscription(team).subscription

      assert_rejected(:revives_replaced_subscription)
    end

    test "error is reported via internal email on rejected event in prod", %{team: team} do
      patch_env(:environment, "prod")

      replace_with_second_subscription(team)

      assert {:ok, :rejected} =
               updated(occurred_at: "2026-11-12T10:00:00.000000Z", scheduled_change: nil)

      assert %{billing_subscription_id: "sub_second", status: Status.active()} =
               Teams.with_subscription(team).subscription

      assert [%WebhookFailure{billing_event_id: billing_event_id}] =
               Repo.all(WebhookFailure)

      {trace_id, _} = Sentry.get_last_event_id_and_source()

      assert_delivered_email_matches(%{
        to: [nil: "bugs@plausible.io"],
        subject: "Failed Paddle Billing event Sentry Trace " <> subject_trace_id,
        html_body: html_body
      })

      assert subject_trace_id == trace_id
      assert String.contains?(html_body, trace_id)
      assert String.contains?(html_body, billing_event_id)
      assert String.contains?(html_body, "A subscription that the customer replaced earlier")
    end

    test "an older event of a replaced subscription is stale, not illegal", %{team: team} do
      replace_with_second_subscription(team)

      assert {:ok, :stale} =
               updated(occurred_at: "2026-11-10T12:00:00.000000Z", scheduled_change: nil)

      refute Repo.exists?(WebhookFailure)
    end

    test "a canceled subscription can't become active again", %{team: team} do
      created(team)
      cancel()

      assert {:ok, :rejected} =
               updated(occurred_at: "2026-12-11T10:00:00.000000Z", status: "active")

      assert Teams.with_subscription(team).subscription.status == Status.deleted()
      assert_rejected(:reactivates_canceled_subscription)
    end

    test "a canceled subscription still takes changes that keep it cancelled", %{team: team} do
      created(team)
      cancel()

      assert {:ok, :applied} =
               updated(
                 occurred_at: "2026-12-11T10:00:00.000000Z",
                 status: "canceled",
                 next_billed_at: nil,
                 current_billing_period: nil,
                 canceled_at: "2026-12-09T10:00:00.000000Z"
               )

      assert Teams.with_subscription(team).subscription.next_bill_date == ~D[2026-12-09]
      assert [] = Sentry.Test.pop_sentry_reports()
    end

    defp replace_with_second_subscription(team) do
      created(team)

      assert {:ok, :applied} =
               updated(
                 occurred_at: "2026-11-11T10:00:00.000000Z",
                 scheduled_change: %{
                   "action" => "cancel",
                   "effective_at" => "2026-12-10T10:00:00Z"
                 }
               )

      assert {:ok, :applied} =
               created(team, id: "sub_second", occurred_at: "2026-11-20T10:00:00.000000Z")
    end

    defp cancel() do
      assert {:ok, :applied} =
               updated(
                 occurred_at: "2026-12-10T10:00:05.000000Z",
                 status: "canceled",
                 next_billed_at: nil,
                 current_billing_period: nil,
                 canceled_at: "2026-12-10T10:00:00.000000Z"
               )
    end

    defp assert_rejected(reason) do
      assert [%WebhookFailure{error: error}] = Repo.all(WebhookFailure)
      assert error =~ inspect(reason)

      assert [report] = Sentry.Test.pop_sentry_reports()
      assert report.message.formatted == "Illegal Paddle Billing subscription transition"
    end
  end

  describe "subscription.imported" do
    @describetag :skip_extra_billing_run

    setup %{team: team} do
      classic = insert(:subscription, team: team, paddle_subscription_id: "1234567")
      {:ok, classic: classic}
    end

    test "stores the subscription for the team of the imported Classic subscription", %{
      team: team,
      classic: classic
    } do
      classic_paddle_subscription_id = classic.paddle_subscription_id

      assert Teams.with_subscription(team).subscription.type == :classic

      assert {:ok, :applied} = imported(classic_paddle_subscription_id)

      team = Teams.with_subscription(Repo.reload!(team))
      assert team.billing_customer_id == @customer_id

      assert %{
               type: :billing,
               billing_subscription_id: @subscription_id,
               legacy_paddle_subscription_id: ^classic_paddle_subscription_id,
               status: Status.active(),
               next_bill_date: ~D[2026-12-10]
             } = team.subscription
    end

    test "marks the imported Classic subscription as deleted and keeps it as history", %{
      classic: classic
    } do
      assert {:ok, :applied} = imported(classic.paddle_subscription_id)

      assert %{status: Status.deleted(), next_bill_date: next_bill_date} =
               Repo.reload!(classic)

      assert next_bill_date == classic.next_bill_date
    end

    test "doesn't touch the Classic subscription of another team", %{classic: classic} do
      {:ok, other_team} = Teams.get_or_create(new_user())
      other_classic = insert(:subscription, team: other_team)

      assert {:ok, :applied} = imported(classic.paddle_subscription_id)

      assert Repo.reload!(other_classic).status == Status.active()
    end

    test "imports paused and past due subscriptions" do
      for status <- ~w(paused past_due) do
        {:ok, team} = Teams.get_or_create(new_user())
        classic = insert(:subscription, team: team)

        assert {:ok, :applied} =
                 imported(classic.paddle_subscription_id, id: "sub_#{status}", status: status)

        assert Teams.with_subscription(team).subscription.status ==
                 String.to_existing_atom(status)
      end
    end

    test "records the event with its payload", %{team: team, classic: classic} do
      event = imported_event(classic.paddle_subscription_id)

      assert {:ok, :applied} = Webhooks.subscription_imported(event)

      assert %{team_id: team_id, original_event_type: :"subscription.imported"} =
               Repo.one!(SubscriptionEvent)

      assert team_id == team.id
    end

    test "ignores a duplicate delivery", %{classic: classic} do
      event = imported_event(classic.paddle_subscription_id)

      assert {:ok, :applied} = Webhooks.subscription_imported(event)
      assert {:ok, :duplicate} = Webhooks.subscription_imported(event)
    end

    test "lets subscription.updated apply to the imported subscription", %{
      team: team,
      classic: classic
    } do
      imported(classic.paddle_subscription_id)

      assert {:ok, :applied} =
               updated(occurred_at: "2026-11-11T10:00:00.000000Z", status: "past_due")

      assert Teams.with_subscription(team).subscription.status == Status.past_due()
    end

    test "sends no emails", %{classic: classic} do
      imported(classic.paddle_subscription_id)

      assert_no_emails_delivered()
    end

    test "takes a lock on the team", %{classic: classic} do
      assert {:ok, :applied} = imported(classic.paddle_subscription_id)
      assert advisory_locks() == 1
    end

    test "rejects an unknown Classic subscription and keeps the event" do
      assert {:error, :classic_subscription_not_found} = imported("999999")

      assert [%{error: error}] = Repo.all(WebhookFailure)
      assert error == inspect(:classic_subscription_not_found)
      refute Repo.exists?(Plausible.Billing.PaddleBilling.Subscription)
    end

    test "rejects an event without the Classic subscription id" do
      for import_meta <- [nil, %{"imported_from" => "paddle_classic"}] do
        event = subscription_event("subscription.imported", data: %{import_meta: import_meta})

        assert {:error, :invalid_import_meta} = Webhooks.subscription_imported(event)
      end

      refute Repo.exists?(Plausible.Billing.PaddleBilling.Subscription)
    end

    test "doesn't replace a live Billing subscription of the team", %{
      team: team,
      classic: classic
    } do
      Plausible.Test.Support.Sentry.setup(self())
      created(team)

      assert {:ok, :rejected} = imported(classic.paddle_subscription_id, id: "sub_imported")

      assert Teams.with_subscription(team).subscription.billing_subscription_id ==
               @subscription_id

      assert Repo.reload!(classic).status == Status.active()
    end

    test "fails when the team has more than one Classic subscription, until it's settled", %{
      team: team,
      classic: classic
    } do
      Plausible.Test.Support.Sentry.setup(self())
      other_classic = insert(:subscription, team: team)
      event = imported_event(classic.paddle_subscription_id)

      reason = {:unexpected_classic_subscriptions, %{team_id: team.id, count: 2}}

      assert {:error, ^reason} = Webhooks.subscription_imported(event)

      assert Repo.reload!(team).billing_customer_id == nil
      refute Repo.exists?(Plausible.Billing.PaddleBilling.Subscription)
      refute Repo.exists?(SubscriptionEvent)
      assert Repo.reload!(classic).status == Status.active()
      assert Repo.reload!(other_classic).status == Status.active()

      assert [%WebhookFailure{error: error}] = Repo.all(WebhookFailure)
      assert error == inspect(reason)

      assert [report] = Sentry.Test.pop_sentry_reports()

      assert report.message.formatted ==
               "Team of the imported subscription doesn't have exactly one Classic subscription"

      Repo.delete!(other_classic)

      assert {:ok, :applied} = Webhooks.subscription_imported(event)
      assert Repo.reload!(classic).status == Status.deleted()
    end

    test "reports more than one Classic subscription via internal email in prod", %{
      team: team,
      classic: classic
    } do
      patch_env(:environment, "prod")
      insert(:subscription, team: team)

      assert {:error, _} = imported(classic.paddle_subscription_id)

      {trace_id, _} = Sentry.get_last_event_id_and_source()

      assert_delivered_email_matches(%{
        to: [nil: "bugs@plausible.io"],
        subject: "Failed Paddle Billing event Sentry Trace " <> subject_trace_id,
        html_body: html_body
      })

      assert subject_trace_id == trace_id
      assert html_body =~ "team #{team.id}"
      assert html_body =~ "The team has 2 Classic subscriptions"
    end

    test "sends the internal email only on the first failure of an import", %{
      team: team,
      classic: classic
    } do
      Plausible.Test.Support.Sentry.setup(self())
      patch_env(:environment, "prod")
      insert(:subscription, team: team)
      event = imported_event(classic.paddle_subscription_id)

      assert {:error, _} = Webhooks.subscription_imported(event)
      assert_delivered_email_matches(%{to: [nil: "bugs@plausible.io"]})

      assert {:error, _} = Webhooks.subscription_imported(event)
      assert_no_emails_delivered()

      assert length(Repo.all(WebhookFailure)) == 2
      assert length(Sentry.Test.pop_sentry_reports()) == 2
    end

    test "sends the internal email for each failing import event", %{
      team: team,
      classic: classic
    } do
      patch_env(:environment, "prod")
      insert(:subscription, team: team)

      assert {:error, _} = imported(classic.paddle_subscription_id)
      assert_delivered_email_matches(%{to: [nil: "bugs@plausible.io"]})

      assert {:error, _} = imported(classic.paddle_subscription_id)
      assert_delivered_email_matches(%{to: [nil: "bugs@plausible.io"]})
    end
  end

  describe "locking" do
    test "events of a team share one lock, whatever their subscription", %{team: team} do
      assert advisory_locks() == 0

      assert {:ok, :applied} = created(team)
      assert advisory_locks() == 1

      assert {:ok, :applied} =
               updated(
                 scheduled_change: %{
                   "action" => "cancel",
                   "effective_at" => "2026-12-10T10:00:00Z"
                 }
               )

      assert {:ok, :applied} = created(team, id: "sub_second")
      assert advisory_locks() == 1
    end

    test "events of different teams take different locks", %{team: team} do
      {:ok, other_team} = Teams.get_or_create(new_user())

      created(team)
      created(other_team, id: "sub_other")

      assert advisory_locks() == 2
    end

    test "a user-based lock is acquired for a created event without a team yet" do
      event =
        subscription_event("subscription.created",
          data: %{custom_data: %{"user_id" => new_user().id}}
        )

      assert {:ok, :applied} = Webhooks.subscription_created(event)
      assert advisory_locks() == 1
    end

    test "a user-based lock is acquired when the team id in custom data is unusable" do
      for {team_id, i} <- Enum.with_index([nil, 0, ""]) do
        event =
          subscription_event("subscription.created",
            data: %{
              id: "sub_#{i}",
              custom_data: %{"team_id" => team_id, "user_id" => new_user().id}
            }
          )

        assert {:ok, :applied} = Webhooks.subscription_created(event)
      end

      assert advisory_locks() == 3
    end

    test "no lock is taken for a subscription that doesn't exist" do
      assert {:error, :subscription_not_found} = updated(id: "sub_unknown")
      assert advisory_locks() == 0
    end
  end

  defp custom_data(team), do: %{"team_id" => team.id}

  defp created(team, data \\ []) do
    {occurred_at, data} = Keyword.pop(data, :occurred_at)
    data = data |> Map.new() |> Map.put(:custom_data, custom_data(team))

    "subscription.created"
    |> subscription_event(event_overrides(occurred_at, data))
    |> Webhooks.subscription_created()
  end

  defp imported(classic_id, data \\ []) do
    classic_id
    |> imported_event(data)
    |> Webhooks.subscription_imported()
  end

  defp imported_event(classic_id, data \\ []) do
    import_meta = %{"external_id" => classic_id, "imported_from" => "paddle_classic"}
    data = data |> Map.new() |> Map.put(:import_meta, import_meta)

    subscription_event("subscription.imported", data: data)
  end

  defp updated(data) do
    {occurred_at, data} = Keyword.pop(data, :occurred_at)

    "subscription.updated"
    |> subscription_event(event_overrides(occurred_at, Map.new(data)))
    |> Webhooks.subscription_updated()
  end

  defp event_overrides(nil, data), do: [data: data]
  defp event_overrides(occurred_at, data), do: [data: data, occurred_at: occurred_at]
end
