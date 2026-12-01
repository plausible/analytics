defmodule PlausibleWeb.DevSubscriptionController do
  use Plausible

  on_ee do
    use PlausibleWeb, :controller

    alias Plausible.Billing.DevSubscriptions
    alias Plausible.Billing.PaddleBilling
    alias Plausible.Auth.User
    alias Plausible.Teams.Team
    alias Plausible.Teams

    require Plausible.Billing

    plug PlausibleWeb.RequireAccountPlug

    plug Plausible.Plugs.AuthorizeTeamAccess, Plausible.Billing.allowed_roles()

    def create_form(conn, %{"plan_id" => plan_id}) do
      render(conn, "create_dev_subscription.html",
        back_link: ~p"/billing/choose-plan",
        plan_id: plan_id,
        subscription_type: Teams.Billing.new_subscription_type(conn.assigns[:current_team])
      )
    end

    def update_form(conn, _params) do
      team = conn.assigns.current_team |> Teams.with_subscription()

      if is_nil(team.subscription),
        do: raise("Can't render subscription update form without subscription")

      render(conn, "update_dev_subscription.html",
        back_link: ~p"/settings/billing/subscription",
        current_status: team.subscription.status
      )
    end

    def cancel_form(conn, _params) do
      team = conn.assigns.current_team |> Teams.with_subscription()

      if is_nil(team.subscription),
        do: raise("Can't render subscription cancel form without subscription")

      render(conn, "cancel_dev_subscription.html",
        back_link: ~p"/settings/billing/subscription",
        enterprise_plan?: Teams.Billing.enterprise_configured?(team)
      )
    end

    def create(conn, %{"plan_id" => plan_id}) do
      for_team =
        case conn.assigns do
          %{current_team: %Team{} = team} -> team
          %{current_user: %User{} = user} -> Teams.force_create_my_team(user)
        end

      case Teams.Billing.new_subscription_type(for_team) do
        :classic ->
          DevSubscriptions.create(for_team.id, plan_id)
          redirect(conn, to: ~p"/settings/billing/subscription")

        :billing ->
          for_team
          |> PaddleBilling.DevSubscriptions.create(conn.assigns.current_user, plan_id)
          |> respond(conn, "Paddle Billing subscription created")
      end
    end

    def update(conn, %{"status" => status}) do
      team = conn.assigns.current_team

      if billing?(team) do
        team
        |> PaddleBilling.DevSubscriptions.update(status)
        |> respond(conn, "Subscription status set to '#{status}'")
      else
        :ok = DevSubscriptions.update(team.id, status)
        respond(:ok, conn, "Subscription status set to '#{status}'")
      end
    end

    def cancel(conn, %{"action" => action}) do
      team = conn.assigns.current_team

      if billing?(team) do
        cancel_billing(team, action)
        |> respond(conn, cancel_message(action))
      else
        cancel_classic(team, action)
        respond(:ok, conn, cancel_message(action))
      end
    end

    defp cancel_classic(team, action) do
      case action do
        "cancel" -> DevSubscriptions.cancel(team.id)
        "cancel_and_expire" -> DevSubscriptions.cancel(team.id, set_expired?: true)
        "delete" -> DevSubscriptions.delete(team.id)
        "delete_enterprise" -> DevSubscriptions.delete(team.id, delete_enterprise?: true)
      end
    end

    defp cancel_billing(team, action) do
      case action do
        "cancel" ->
          PaddleBilling.DevSubscriptions.cancel(team)

        "cancel_and_expire" ->
          PaddleBilling.DevSubscriptions.cancel(team, set_expired?: true)

        "delete" ->
          PaddleBilling.DevSubscriptions.delete(team)

        "delete_enterprise" ->
          PaddleBilling.DevSubscriptions.delete(team, delete_enterprise?: true)
      end
    end

    defp cancel_message("cancel"), do: "Subscription cancelled"
    defp cancel_message("cancel_and_expire"), do: "Subscription cancelled and set as 'expired'"
    defp cancel_message("delete"), do: "Subscription deleted"
    defp cancel_message("delete_enterprise"), do: "Subscription and enterprise plans deleted"

    defp billing?(team), do: match?(%{type: :billing}, Teams.Billing.get_subscription(team))

    defp respond(:ok, conn, message) do
      conn
      |> put_flash(:success, message)
      |> redirect(to: ~p"/settings/billing/subscription")
    end

    defp respond({:error, reason}, conn, _message) do
      reason = if is_binary(reason), do: reason, else: inspect(reason)

      conn
      |> put_flash(:error, "Paddle Billing: #{reason}")
      |> redirect(to: ~p"/settings/billing/subscription")
    end
  end
end
