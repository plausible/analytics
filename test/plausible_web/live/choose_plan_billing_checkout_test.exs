defmodule PlausibleWeb.Live.ChoosePlanBillingCheckoutTest do
  # Not async: one test enables the flag globally
  use PlausibleWeb.ConnCase, async: false

  on_ee do
    @moduletag :ee_only

    import Phoenix.LiveViewTest

    alias Plausible.Billing.Plans
    alias Plausible.Repo

    @v5_growth_200k_yearly_plan_id "910434"
    @yearly_interval_button ~s/label[phx-click="set_interval"][phx-value-interval="yearly"]/
    @slider_input ~s/input[name="slider"]/
    @growth_checkout_button "#growth-checkout"

    setup [:create_user, :log_in]

    test "opens the Billing checkout for a team without a subscription", %{
      conn: conn,
      user: user
    } do
      team = new_site(owner: user).team
      FunWithFlags.enable(:billing_subscriptions, for_actor: team)

      assert %{
               "items" => [%{"priceId" => growth_200k_yearly_price_id(), "quantity" => 1}],
               "customer" => %{"email" => user.email},
               "customData" => %{"team_id" => team.id, "user_id" => user.id},
               "settings" => %{
                 "displayMode" => "overlay",
                 "allowLogout" => false,
                 "successUrl" => PlausibleWeb.Endpoint.url() <> ~p"/billing/upgrade-success"
               }
             } == growth_200k_yearly_checkout(conn)
    end

    test "opens the Billing checkout without a team, for the user only", %{
      conn: conn,
      user: user
    } do
      FunWithFlags.enable(:billing_subscriptions)

      try do
        checkout = growth_200k_yearly_checkout(conn)

        assert checkout["items"] == [
                 %{"priceId" => growth_200k_yearly_price_id(), "quantity" => 1}
               ]

        assert checkout["customData"] == %{"user_id" => user.id}
      after
        FunWithFlags.clear(:billing_subscriptions)
      end
    end

    test "opens the Billing checkout for a team with an expired Billing subscription", %{
      conn: conn,
      user: user
    } do
      team =
        new_site(owner: user).team
        |> Ecto.Changeset.change(billing_customer_id: "ctm_1")
        |> Repo.update!()

      insert(:billing_subscription, team: team, billing_customer_id: "ctm_1", status: :deleted)

      assert %{"items" => [%{"priceId" => price_id}]} = growth_200k_yearly_checkout(conn)
      assert price_id == growth_200k_yearly_price_id()
    end

    @tag :skip_extra_billing_run
    test "opens the Billing checkout for a team with a cancelled Classic subscription that still runs",
         %{conn: conn, user: user} do
      team = new_site(owner: user).team
      insert(:subscription, team: team, status: :deleted, next_bill_date: Date.utc_today())
      FunWithFlags.enable(:billing_subscriptions, for_actor: team)

      assert %{"items" => [%{"priceId" => price_id}]} = growth_200k_yearly_checkout(conn)
      assert price_id == growth_200k_yearly_price_id()
    end

    @tag :skip_extra_billing_run
    test "opens the Billing checkout for a team with an expired Classic subscription", %{
      conn: conn,
      user: user
    } do
      team = new_site(owner: user).team
      insert(:subscription, team: team, status: :deleted, next_bill_date: ~D[2020-01-01])
      FunWithFlags.enable(:billing_subscriptions, for_actor: team)

      assert %{"items" => [%{"priceId" => price_id}]} = growth_200k_yearly_checkout(conn)
      assert price_id == growth_200k_yearly_price_id()
    end

    defp growth_200k_yearly_checkout(conn) do
      {:ok, lv, _doc} = live(conn, ~p"/billing/choose-plan")

      lv |> element(@slider_input) |> render_change(%{slider: 2})
      doc = lv |> element(@yearly_interval_button) |> render_click()

      [[_, params]] =
        Regex.scan(
          ~r/Paddle\.Checkout\.open\((.*?)\)/,
          text_of_attr(find(doc, @growth_checkout_button), "onclick")
        )

      Jason.decode!(params)
    end

    defp growth_200k_yearly_price_id() do
      Plans.find(@v5_growth_200k_yearly_plan_id).billing_yearly_price_id
    end
  end
end
