defmodule PlausibleWeb.BillingController do
  use PlausibleWeb, :controller
  use Plausible.Repo

  require Logger
  require Plausible.Billing

  alias Plausible.Billing
  alias Plausible.Billing.{Plans, Subscription, Subscriptions}

  plug PlausibleWeb.RequireAccountPlug

  plug Plausible.Plugs.AuthorizeTeamAccess, Billing.allowed_roles()

  def ping_subscription(%Plug.Conn{} = conn, _params) do
    subscribed? = Plausible.Teams.Billing.has_active_subscription?(conn.assigns.current_team)

    json(conn, %{is_subscribed: subscribed?})
  end

  def choose_plan(conn, _params) do
    team = conn.assigns.current_team

    if Plausible.Teams.Billing.enterprise_configured?(team) do
      redirect(conn, to: ~p"/billing/upgrade-to-enterprise-plan")
    else
      render(conn, "choose_plan.html",
        live_module: PlausibleWeb.Live.ChoosePlan,
        hide_header?: true,
        disable_global_notices?: true,
        skip_plausible_tracking: true,
        connect_live_socket: true
      )
    end
  end

  def upgrade_to_enterprise_plan(conn, _params) do
    team = conn.assigns.current_team
    subscription = Plausible.Teams.Billing.get_subscription(team)
    latest_enterprise_plan = Billing.latest_enterprise_plan(team)

    subscription_resumable? = Subscriptions.resumable?(subscription)

    subscribed_to_latest? =
      subscription_resumable? and not is_nil(latest_enterprise_plan) and
        Plans.subscribed_to_enterprise?(subscription, latest_enterprise_plan)

    cond do
      is_nil(latest_enterprise_plan) ->
        redirect(conn, to: ~p"/billing/choose-plan")

      Subscriptions.halted?(subscription) ->
        redirect(conn, to: ~p"/settings/billing/subscription")

      subscribed_to_latest? or Subscription.manual_subscription?(subscription) ->
        render(conn, "change_enterprise_plan_contact_us.html", skip_plausible_tracking: true)

      true ->
        price =
          Plans.get_price_for(
            latest_enterprise_plan,
            PlausibleWeb.RemoteIP.get(conn),
            Plausible.Teams.Billing.new_subscription_type(team)
          )

        render(conn, "upgrade_to_enterprise_plan.html",
          latest_enterprise_plan: latest_enterprise_plan,
          price: price,
          subscription_resumable: subscription_resumable?,
          contact_link: "https://plausible.io/contact",
          skip_plausible_tracking: true
        )
    end
  end

  def upgrade_success(conn, _params) do
    render(conn, "upgrade_success.html", disable_global_notices?: true)
  end

  def change_plan_preview(conn, %{"plan_id" => new_plan_id}) do
    team = conn.assigns.current_team
    current_user = conn.assigns.current_user
    subscription = Plausible.Teams.Billing.active_subscription_for(team)

    case preview_subscription(subscription, new_plan_id) do
      {:ok, {subscription, preview_info}} ->
        render(conn, "change_plan_preview.html",
          back_link: ~p"/billing/choose-plan",
          skip_plausible_tracking: true,
          subscription: subscription,
          preview_info: preview_info
        )

      {:error, reason} ->
        msg =
          "Something went wrong with loading your plan change information. Please try again, or contact us at support@plausible.io if the issue persists."

        Sentry.capture_message("Error loading change plan preview",
          extra: %{
            message: msg,
            reason: inspect(reason),
            new_plan_id: new_plan_id,
            team_id: team.id,
            user_id: current_user.id
          }
        )

        conn
        |> put_flash(:error, msg)
        |> redirect(to: ~p"/billing/choose-plan")
    end
  end

  def change_plan(conn, %{"new_plan_id" => new_plan_id}) do
    team = conn.assigns.current_team

    case Plausible.Teams.Billing.change_plan(team, new_plan_id) do
      {:ok, _subscription} ->
        conn
        |> put_flash(:success, "Plan changed successfully")
        |> redirect(to: ~p"/settings/billing/subscription")

      {:error, e} ->
        msg =
          case e do
            {:over_plan_limits, exceeded_limits} ->
              "Unable to subscribe to this plan because the following limits are exceeded: #{PlausibleWeb.TextHelpers.pretty_list(exceeded_limits)}"

            %{"code" => 147} ->
              # https://developer.paddle.com/api-reference/intro/api-error-codes
              "We were unable to charge your card. Click 'update billing info' to update your payment details and try again."

            %{"message" => msg} when not is_nil(msg) ->
              msg

            _ ->
              "Something went wrong. Please try again or contact support at support@plausible.io"
          end

        Sentry.capture_message("Error changing plans",
          extra: %{
            errors: inspect(e),
            message: msg,
            new_plan_id: new_plan_id,
            team_id: team.id,
            user_id: conn.assigns.current_user.id
          }
        )

        conn
        |> put_flash(:error, msg)
        |> redirect(to: ~p"/settings/billing/subscription")
    end
  end

  def redirect_billing_portal(conn, %{"destination" => destination})
      when destination in ["cancel_subscription", "update_subscription_payment_method"] do
    team = conn.assigns.current_team
    subscription = Plausible.Teams.Billing.get_subscription(team)

    if subscription && subscription.type == :billing &&
         Plausible.Billing.Subscriptions.resumable?(subscription) do
      case Plausible.Billing.PaddleBilling.api().create_portal_session(
             subscription.billing_customer_id,
             subscription.billing_subscription_id
           ) do
        {:ok, %{"urls" => %{"subscriptions" => [%{^destination => url}]}}} ->
          redirect(conn, external: url)

        other ->
          Sentry.capture_message("Failed to obtain Paddle Billing portal session",
            extra: %{
              response: inspect(other),
              team_id: team.id,
              billing_subscription_id: subscription.billing_subscription_id
            }
          )

          conn
          |> put_flash(:error, "Failed to make redirect")
          |> redirect(to: ~p"/settings/billing/subscription")
      end
    else
      conn
      |> put_flash(:error, "No active subscription")
      |> redirect(to: ~p"/settings/billing/subscription")
    end
  end

  def redirect_billing_invoice(conn, %{"transaction_id" => transaction_id})
      when is_binary(transaction_id) do
    team = conn.assigns.current_team
    subscription = Plausible.Teams.Billing.get_subscription(team)

    if subscription && subscription.type == :billing do
      case Plausible.Billing.PaddleBilling.api().get_invoice(
             subscription.billing_subscription_id,
             transaction_id
           ) do
        {:ok, %{"url" => invoice_url}} ->
          redirect(conn, external: invoice_url)

        other ->
          Sentry.capture_message("Failed to obtain Paddle Billing invoice URL",
            extra: %{
              response: inspect(other),
              team_id: conn.assigns.current_team.id,
              transaction_id: transaction_id
            }
          )

          conn
          |> put_flash(:error, "Failed to make redirect")
          |> redirect(to: ~p"/settings/billing/subscription")
      end
    else
      conn
      |> put_flash(:error, "Invalid transaction")
      |> redirect(to: ~p"/settings/billing/subscription")
    end
  end

  defp preview_subscription(nil, _new_plan_id), do: {:error, :no_subscription}

  defp preview_subscription(subscription, new_plan_id) do
    with {:ok, preview_info} <- Billing.change_plan_preview(subscription, new_plan_id) do
      {:ok, {subscription, preview_info}}
    end
  end
end
