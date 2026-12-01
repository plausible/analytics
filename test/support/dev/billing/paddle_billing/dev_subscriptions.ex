defmodule Plausible.Billing.PaddleBilling.DevSubscriptions do
  @moduledoc """
  Paddle Billing subscriptions in the :dev environment.

  Each action changes a real subscription in the Paddle sandbox, then posts
  the resulting `subscription.*` event, signed, to the local webhook endpoint.
  The event is the one Paddle sent to a notification destination. When no
  destination receives it, the event is built from the sandbox subscription.
  """

  use Plausible

  on_ee do
    use PlausibleWeb.VerifiedRoutes

    import Ecto.Query

    alias Plausible.Billing.EnterprisePlan
    alias Plausible.Billing.PaddleBilling
    alias Plausible.Billing.PaddleBilling.{DevSandbox, WebhookSignature}
    alias Plausible.HTTPClient
    alias Plausible.Repo
    alias Plausible.Teams

    require Logger

    def create(team, user, plan_id) do
      since = DateTime.utc_now()

      with {:ok, price_id} <- Plausible.Billing.billing_price_id(team.id, plan_id),
           {:ok, customer_id} <- customer_id(team, user),
           {:ok, address_id} <- DevSandbox.create_address(customer_id),
           {:ok, _transaction} <-
             DevSandbox.create_billed_transaction(customer_id, address_id, price_id, %{
               team_id: team.id,
               user_id: user.id
             }),
           {:ok, subscription} <- DevSandbox.await_subscription(customer_id, team.id, since) do
        replay("subscription.created", subscription["id"], since)
      end
    end

    def update(team, "paused") do
      change(team, &DevSandbox.pause/1)
    end

    def update(team, "active") do
      with {:ok, id} <- subscription_id(team),
           {:ok, %{"status" => status} = subscription} <- DevSandbox.get_subscription(id) do
        if status == "paused" do
          change(team, &DevSandbox.resume/1)
        else
          post_event(build_event("subscription.updated", subscription))
        end
      end
    end

    def update(team, "past_due") do
      with {:ok, id} <- subscription_id(team),
           {:ok, subscription} <- DevSandbox.get_subscription(id) do
        post_event(build_event("subscription.updated", %{subscription | "status" => "past_due"}))
      end
    end

    def cancel(team, opts \\ []) do
      if Keyword.get(opts, :set_expired?, false) do
        with :ok <- change(team, &DevSandbox.cancel(&1, "immediately")) do
          expire(team)
        end
      else
        change(team, &DevSandbox.cancel(&1, "next_billing_period"))
      end
    end

    @doc """
    Cancels the sandbox subscription and deletes it locally, so the team can
    subscribe again.
    """
    def delete(team, opts \\ []) do
      with {:ok, id} <- subscription_id(team) do
        DevSandbox.cancel(id, "immediately")
        Repo.delete_all(from s in PaddleBilling.Subscription, where: s.team_id == ^team.id)

        if Keyword.get(opts, :delete_enterprise?, false) do
          Repo.delete_all(from e in EnterprisePlan, where: e.team_id == ^team.id)
        end

        :ok
      end
    end

    defp change(team, action) do
      since = DateTime.utc_now()

      with {:ok, id} <- subscription_id(team),
           {:ok, _subscription} <- action.(id) do
        replay("subscription.updated", id, since)
      end
    end

    defp replay(event_type, subscription_id, since) do
      case DevSandbox.await_event(event_type, subscription_id, since) do
        {:ok, event} ->
          post_event(event)

        {:error, :timeout} ->
          Logger.warning(
            "No #{event_type} notification for #{subscription_id}, building the event locally"
          )

          with {:ok, subscription} <- DevSandbox.get_subscription(subscription_id) do
            post_event(build_event(event_type, subscription))
          end

        error ->
          error
      end
    end

    defp build_event(event_type, subscription) do
      %{
        "event_id" => "evt_dev_#{System.unique_integer([:positive])}",
        "event_type" => event_type,
        "occurred_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "notification_id" => nil,
        "data" => subscription
      }
    end

    defp post_event(event) do
      body = Jason.encode!(event)
      ts = System.system_time(:second)
      signature = WebhookSignature.sign(body, ts, PaddleBilling.webhook_secret())

      headers = [
        {"content-type", "application/json"},
        {"paddle-signature", "ts=#{ts};h1=#{signature}"}
      ]

      case HTTPClient.post(webhook_url(), headers, body) do
        {:ok, _response} ->
          :ok

        {:error, %HTTPClient.Non200Error{reason: %{status: status}}} ->
          {:error, "the local webhook endpoint answered #{status} to #{event["event_id"]}"}

        error ->
          error
      end
    end

    defp webhook_url(), do: PlausibleWeb.Endpoint.url() <> ~p"/api/paddle-billing/webhook"

    defp expire(team) do
      Repo.update_all(
        from(s in PaddleBilling.Subscription, where: s.team_id == ^team.id),
        set: [next_bill_date: Date.add(Date.utc_today(), -1)]
      )

      :ok
    end

    defp subscription_id(team) do
      case Teams.Billing.get_subscription(team) do
        %{type: :billing, billing_subscription_id: id} -> {:ok, id}
        _ -> {:error, :no_subscription}
      end
    end

    defp customer_id(%{billing_customer_id: id}, user) when is_binary(id),
      do: DevSandbox.set_customer_name(id, user.name)

    defp customer_id(_team, user), do: DevSandbox.create_customer(user.email, user.name)
  end
end
