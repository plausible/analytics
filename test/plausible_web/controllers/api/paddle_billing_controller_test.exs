defmodule PlausibleWeb.Api.PaddleBillingControllerTest do
  use PlausibleWeb.ConnCase, async: false
  use Plausible.Repo
  use Plausible.Teams.Test
  use Bamboo.Test, shared: true

  import ExUnit.CaptureLog
  import Plausible.Billing.PaddleBilling.WebhookFixtures

  require Plausible.Billing.Subscription.Status

  alias Plausible.Billing.PaddleBilling.{SubscriptionEvent, WebhookFailure}
  alias Plausible.Billing.Subscription.Status
  alias Plausible.Teams

  @moduletag :ee_only

  setup do
    user = new_user()
    {:ok, team} = Teams.get_or_create(user)
    {:ok, user: user, team: team}
  end

  defp created_event(team, data \\ %{}) do
    subscription_event("subscription.created",
      data: Map.put(data, :custom_data, %{"team_id" => team.id})
    )
  end

  describe "authentication" do
    test "accepts a correctly signed event", %{conn: conn, team: team} do
      conn = post_signed(conn, created_event(team))

      assert response(conn, 200)
      assert %{type: :billing} = Teams.with_subscription(team).subscription
    end

    test "verifies the signature over the raw body, not the parsed one", %{conn: conn, team: team} do
      conn = post_signed(conn, created_event(team), pretty: true)

      assert response(conn, 200)
      assert %{type: :billing} = Teams.with_subscription(team).subscription
    end

    test "rejects an event without the signature header", %{conn: conn, team: team} do
      log =
        capture_log(fn ->
          assert conn |> post_signed(created_event(team), signature_header: nil) |> response(400)
        end)

      assert log =~ "Rejected Paddle Billing webhook: malformed_header"
      refute Teams.with_subscription(team).subscription
    end

    test "rejects an event signed with another secret", %{conn: conn, team: team} do
      log =
        capture_log(fn ->
          assert conn
                 |> post_signed(created_event(team), secret: "pdl_ntfset_someone_else")
                 |> response(400)
        end)

      assert log =~ "Rejected Paddle Billing webhook: invalid_signature"
      refute Teams.with_subscription(team).subscription
    end

    test "rejects an event whose body was changed after signing", %{conn: conn, team: team} do
      event = created_event(team)
      tampered = Jason.encode!(put_in(event, ["data", "status"], "paused"))

      log =
        capture_log(fn ->
          assert conn |> post_signed(event, send_body: tampered) |> response(400)
        end)

      assert log =~ "Rejected Paddle Billing webhook: invalid_signature"
      refute Teams.with_subscription(team).subscription
    end

    test "rejects a replayed event with an old timestamp", %{conn: conn, team: team} do
      log =
        capture_log(fn ->
          assert conn
                 |> post_signed(created_event(team), ts: System.system_time(:second) - 60)
                 |> response(400)
        end)

      assert log =~ "Rejected Paddle Billing webhook: stale_timestamp"
      refute Teams.with_subscription(team).subscription
    end

    test "rejects everything when the secret is not configured", %{conn: conn, team: team} do
      patch_env(:paddle_billing, webhook_secret: nil)

      log =
        capture_log(fn ->
          assert conn |> post_signed(created_event(team), secret: "anything") |> response(400)
        end)

      assert log =~ "Rejected Paddle Billing webhook: missing_secret"
      refute Teams.with_subscription(team).subscription
    end
  end

  describe "processing" do
    test "stores the subscription once, however many times the event is delivered", %{
      conn: conn,
      team: team
    } do
      event = created_event(team)

      assert conn |> post_signed(event) |> response(200)
      assert build_conn() |> post_signed(event) |> response(200)

      assert %{type: :billing} = Teams.with_subscription(team).subscription
      assert Repo.aggregate(SubscriptionEvent, :count) == 1
    end

    @tag :skip_extra_billing_run
    test "applies subscription.imported", %{conn: conn, team: team} do
      classic = insert(:subscription, team: team)

      imported =
        subscription_event("subscription.imported",
          data: %{
            import_meta: %{
              "external_id" => classic.paddle_subscription_id,
              "imported_from" => "paddle_classic"
            }
          }
        )

      assert conn |> post_signed(imported) |> response(200)

      assert %{type: :billing} = Teams.with_subscription(team).subscription
    end

    test "applies subscription.updated", %{conn: conn, team: team} do
      assert conn |> post_signed(created_event(team)) |> response(200)

      updated =
        subscription_event("subscription.updated",
          occurred_at: "2026-11-11T10:00:00.000000Z",
          data: %{status: "past_due"}
        )

      assert build_conn() |> post_signed(updated) |> response(200)

      assert Teams.with_subscription(team).subscription.status == Status.past_due()
      assert_no_emails_delivered()
    end

    test "emails the team when a cancellation is scheduled", %{
      conn: conn,
      user: user,
      team: team
    } do
      assert conn |> post_signed(created_event(team)) |> response(200)

      cancellation =
        subscription_event("subscription.updated",
          occurred_at: "2026-11-11T10:00:00.000000Z",
          data: %{
            scheduled_change: %{"action" => "cancel", "effective_at" => "2026-12-10T10:00:00Z"}
          }
        )

      assert build_conn() |> post_signed(cancellation) |> response(200)

      assert Teams.with_subscription(team).subscription.status == Status.deleted()

      assert_email_delivered_with(
        to: [nil: user.email],
        subject: "Where did Plausible fall short?"
      )
    end

    test "applies an update that arrived before its subscription, once Paddle retries it", %{
      conn: conn,
      team: team
    } do
      update =
        subscription_event("subscription.updated",
          occurred_at: "2026-11-11T10:00:00.000000Z",
          data: %{status: "past_due"}
        )

      log =
        capture_log(fn ->
          assert conn |> post_signed(update) |> response(400)
        end)

      assert log =~ "Error processing Paddle Billing webhook: :subscription_not_found"

      event_id = update["event_id"]

      assert [%WebhookFailure{billing_event_id: ^event_id, error: ":subscription_not_found"}] =
               Repo.all(WebhookFailure)

      refute Repo.exists?(from e in SubscriptionEvent, where: e.billing_event_id == ^event_id)

      assert build_conn() |> post_signed(created_event(team)) |> response(200)
      assert Teams.with_subscription(team).subscription.status == Status.active()

      assert build_conn() |> post_signed(update) |> response(200)
      assert Teams.with_subscription(team).subscription.status == Status.past_due()

      assert Repo.exists?(from e in SubscriptionEvent, where: e.billing_event_id == ^event_id)
      assert Repo.aggregate(WebhookFailure, :count) == 1
    end

    test "acknowledges events that are not handled", %{conn: conn, team: team} do
      event = subscription_event("subscription.past_due")

      assert conn |> post_signed(event) |> response(200)
      refute Teams.with_subscription(team).subscription
      refute Repo.exists?(SubscriptionEvent)
    end

    test "acknowledges an illegal transition, so Paddle doesn't retry it", %{
      conn: conn,
      team: team
    } do
      Plausible.Test.Support.Sentry.setup(self())
      assert conn |> post_signed(created_event(team)) |> response(200)

      second = created_event(team, %{id: "sub_second"})

      assert build_conn() |> post_signed(second) |> response(200)

      assert Teams.with_subscription(team).subscription.billing_subscription_id !=
               "sub_second"

      assert [report] = Sentry.Test.pop_sentry_reports()

      assert report.message.formatted == "Illegal Paddle Billing subscription transition"
      assert report.extra.reason == "{:illegal_transition, :overwrites_live_subscription}"
      assert report.extra.billing_subscription_id == "sub_second"
    end

    test "responds with an error when the event can't be processed, so Paddle retries", %{
      conn: conn
    } do
      no_custom_data = subscription_event("subscription.created")
      unknown = subscription_event("subscription.updated", data: %{id: "sub_unknown"})

      log =
        capture_log(fn ->
          assert conn |> post_signed(no_custom_data) |> response(400)
          assert build_conn() |> post_signed(unknown) |> response(400)
        end)

      assert log =~ "Error processing Paddle Billing webhook: :invalid_custom_data"
      assert log =~ "Error processing Paddle Billing webhook: :subscription_not_found"
    end
  end
end
