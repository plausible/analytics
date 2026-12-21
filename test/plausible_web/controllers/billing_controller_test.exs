defmodule PlausibleWeb.BillingControllerTest do
  use PlausibleWeb.ConnCase, async: true

  import Mox

  require Plausible.Billing.Subscription.Status

  alias Plausible.Billing.Subscription

  @v4_growth_plan "857097"
  @v4_business_plan "857105"

  setup :verify_on_exit!

  setup %{test_pid: test_pid} do
    Plausible.Test.Support.Sentry.setup(test_pid)
  end

  describe "GET /choose-plan" do
    setup [:create_user, :log_in]

    test "redirects to enterprise upgrade page if user has an enterprise plan configured",
         %{conn: conn, user: user} do
      subscribe_to_enterprise_plan(user, paddle_plan_id: "123")

      conn = get(conn, ~p"/billing/choose-plan")
      assert redirected_to(conn) == ~p"/billing/upgrade-to-enterprise-plan"
    end
  end

  describe "POST /change-plan" do
    setup [:create_user, :log_in]

    test "errors if usage exceeds team member limit on the new plan", %{conn: conn, user: user} do
      subscribe_to_plan(user, "123123")

      site = new_site(owner: user)

      for _ <- 1..4 do
        add_guest(site, role: :viewer)
      end

      conn = post(conn, ~p"/billing/change-plan/#{@v4_growth_plan}")

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~
               "Unable to subscribe to this plan because the following limits are exceeded: team member limit"
    end

    test "errors if usage exceeds site limit even when user.next_upgrade_override is true", %{
      conn: conn,
      user: user
    } do
      subscribe_to_plan(user, "123123")

      team =
        user
        |> team_of()
        |> Ecto.Changeset.change(allow_next_upgrade_override: true)
        |> Plausible.Repo.update!()

      for _ <- 1..11, do: new_site(owner: user)

      subscription = Plausible.Repo.get_by(Plausible.Billing.Subscription, team_id: team.id)

      conn = post(conn, ~p"/billing/change-plan/#{@v4_growth_plan}")

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "are exceeded: site limit"
      assert Plausible.Repo.reload!(subscription) == subscription
    end

    @tag :skip_extra_billing_run
    test "can override allowing to upgrade when pageview limit is exceeded", %{
      conn: conn,
      user: user
    } do
      subscribe_to_plan(user, "123123")
      team = team_of(user)
      site = new_site(owner: user)
      now = NaiveDateTime.utc_now()

      generate_usage_for(site, 11_000, NaiveDateTime.shift(now, day: -5))
      generate_usage_for(site, 11_000, NaiveDateTime.shift(now, day: -35))

      conn1 = post(conn, ~p"/billing/change-plan/#{@v4_growth_plan}")

      subscription = Plausible.Repo.get_by(Plausible.Billing.Subscription, team_id: team.id)

      assert Phoenix.Flash.get(conn1.assigns.flash, :error) =~
               "are exceeded: monthly pageview limit"

      assert subscription.paddle_plan_id == "123123"

      user
      |> team_of()
      |> Ecto.Changeset.change(allow_next_upgrade_override: true)
      |> Plausible.Repo.update!()

      conn2 = post(conn, ~p"/billing/change-plan/#{@v4_growth_plan}")

      subscription = Plausible.Repo.reload!(subscription)

      assert Phoenix.Flash.get(conn2.assigns.flash, :success) =~ "Plan changed successfully"
      assert subscription.paddle_plan_id == @v4_growth_plan
    end

    test "switches a Billing subscription to the plan's Paddle price", %{
      conn: conn,
      user: user
    } do
      subscribe_to_billing_plan(user, billing_plan(4, :growth, 10_000).billing_monthly_price_id)
      subscription = user |> team_of() |> subscription_of()
      new_plan = Plausible.Billing.Plans.find(@v4_business_plan)

      expect(Plausible.HTTPClient.Mock, :patch, fn url, _headers, params ->
        assert url ==
                 "https://sandbox-api.paddle.com/subscriptions/#{subscription.billing_subscription_id}"

        assert json_map(params)["items"] == [
                 %{"price_id" => new_plan.billing_monthly_price_id, "quantity" => 1}
               ]

        {:ok,
         paddle_response(
           paddle_subscription(subscription, new_plan.billing_monthly_price_id,
             product_id: new_plan.billing_product_id
           )
         )}
      end)

      conn = post(conn, ~p"/billing/change-plan/#{@v4_business_plan}")

      assert Phoenix.Flash.get(conn.assigns.flash, :success) =~ "Plan changed successfully"

      assert %Subscription{billing_price_id: price_id, next_bill_date: ~D[2027-01-01]} =
               user |> team_of() |> subscription_of()

      assert price_id == new_plan.billing_monthly_price_id
    end

    test "keeps a Billing subscription when Paddle rejects the change", %{
      conn: conn,
      user: user
    } do
      subscribe_to_billing_plan(user, billing_plan(4, :growth, 10_000).billing_monthly_price_id)
      subscription = user |> team_of() |> subscription_of()

      expect(Plausible.HTTPClient.Mock, :patch, fn _url, _headers, _params ->
        {:error,
         Plausible.HTTPClient.Non200Error.new(%Finch.Response{
           status: 400,
           headers: [{"content-type", "application/json"}],
           body: %{"error" => %{"code" => "subscription_locked_pending_changes"}}
         })}
      end)

      conn = post(conn, ~p"/billing/change-plan/#{@v4_business_plan}")

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Something went wrong"
      assert Plausible.Repo.reload!(subscription) == subscription
    end

    @tag :skip_extra_billing_run
    test "calls Paddle API to update subscription", %{conn: conn, user: user} do
      subscribe_to_plan(user, "321321")
      team = team_of(user)

      post(conn, ~p"/billing/change-plan/123123")

      subscription = Plausible.Repo.get_by(Plausible.Billing.Subscription, team_id: team.id)
      assert subscription.paddle_plan_id == "123123"
      assert subscription.next_bill_date == ~D[2019-07-10]
      assert subscription.next_bill_amount == "6.00"
    end
  end

  describe "GET /billing/upgrade-success" do
    setup [:create_user, :create_team, :log_in]

    test "shows success page after user subscribes", %{conn: conn} do
      conn = get(conn, ~p"/billing/upgrade-success")

      assert html_response(conn, 200) =~ "Your account is being upgraded"
    end
  end

  @configured_enterprise_plan_paddle_plan_id "123"

  describe "GET /upgrade-to-enterprise-plan (no enterprise plan configured)" do
    setup [:create_user, :log_in, :create_team]

    test "redirects to the choose plan page", %{conn: conn} do
      conn = get(conn, ~p"/billing/upgrade-to-enterprise-plan")
      assert redirected_to(conn) == ~p"/billing/choose-plan"
    end
  end

  describe "GET /upgrade-to-enterprise-plan (no existing subscription)" do
    setup [:create_user, :log_in, :configure_enterprise_plan]

    test "displays basic page content", %{conn: conn} do
      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      assert doc =~ "Upgrade to Enterprise"
      assert doc =~ "prepared a custom enterprise plan for your account with the following limits"
      assert doc =~ "Questions?"
      assert doc =~ "Contact us"
      assert doc =~ "+ VAT if applicable"
      assert doc =~ "Click the button below to upgrade"
      assert doc =~ "Pay securely via Paddle"
    end

    test "displays info about the enterprise plan to upgrade to", %{conn: conn} do
      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      assert doc =~ ~r/Up to\s*<b>\s*50M\s*<\/b>\s*monthly pageviews/
      assert doc =~ ~r/Up to\s*<b>\s*20k\s*<\/b>\s*sites/
      assert doc =~ ~r/Up to\s*<b>\s*5k\s*<\/b>\s*hourly api requests/
      assert doc =~ ~r/The plan is priced at\s*<b>\s*€123\s*<\/b>\s*/
      assert doc =~ "per year"
    end

    test "data-product attribute on the checkout link is the paddle_plan_id of the enterprise plan",
         %{conn: conn, user: user} do
      {:ok, team} = Plausible.Teams.get_by_owner(user)

      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      assert %{
               "disableLogout" => true,
               "email" => user.email,
               "passthrough" => "ee:#{ee?()};user:#{user.id};team:#{team.id}",
               "product" => @configured_enterprise_plan_paddle_plan_id,
               "success" => ~p"/billing/upgrade-success",
               "theme" => "none"
             } == get_paddle_checkout_params(find(doc, "#paddle-button"))
    end
  end

  describe "GET /upgrade-to-enterprise-plan (no existing subscription, Billing)" do
    setup [:create_user, :log_in]

    setup %{user: user} do
      {:ok, team} = Plausible.Teams.get_or_create(user)
      FunWithFlags.enable(:billing_subscriptions, for_actor: team)
      stub_billing_price("pri_ent", "199900", "EUR")
      {:ok, team: team}
    end

    test "opens the Billing checkout with the price of the enterprise plan", %{
      conn: conn,
      user: user,
      team: team
    } do
      configure_enterprise_plan(%{user: user}, billing_price_id: "pri_ent")

      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      checkout = get_paddle_checkout_params(find(doc, "#paddle-button"))

      assert checkout["items"] == [%{"priceId" => "pri_ent", "quantity" => 1}]
      assert checkout["customer"] == %{"email" => user.email}
      assert checkout["customData"] == %{"team_id" => team.id, "user_id" => user.id}
      assert text(doc) =~ "€1,999"
    end

    test "sells an enterprise plan created in Paddle Billing", %{conn: conn, user: user} do
      subscribe_to_enterprise_plan(user,
        paddle_plan_id: nil,
        billing_product_id: "pro_ent",
        billing_price_id: "pri_ent",
        billing_interval: :yearly,
        subscription?: false
      )

      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      checkout = get_paddle_checkout_params(find(doc, "#paddle-button"))

      assert checkout["items"] == [%{"priceId" => "pri_ent", "quantity" => 1}]
      assert text(doc) =~ "€1,999"
    end

    @tag :skip_extra_billing_run
    test "disables the checkout when the enterprise plan has no Billing price", %{
      conn: conn,
      user: user
    } do
      configure_enterprise_plan(%{user: user})

      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      assert class_of_element(doc, "#paddle-button") =~ "pointer-events-none"
      refute text_of_attr(find(doc, "#paddle-button"), "onclick") =~ "Paddle.Checkout.open"
    end
  end

  describe "GET /upgrade-to-enterprise-plan (active subscription, new enterprise plan configured)" do
    setup [:create_user, :log_in, :subscribe_enterprise, :configure_enterprise_plan]

    setup do
      stub_billing_price("pri_123", "12300", "EUR")
      :ok
    end

    test "displays basic page content", %{conn: conn} do
      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      assert doc =~ "Change subscription plan"
      assert doc =~ "prepared your account for an upgrade to custom limits"
      assert doc =~ "+ VAT if applicable"
      assert doc =~ "calculate the prorated amount that your card will be charged"
      assert doc =~ "Preview changes"
      assert doc =~ "Questions?"
      assert doc =~ "Contact us"
    end

    test "displays info about the enterprise plan to upgrade to", %{conn: conn} do
      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      assert doc =~ ~r/Up to\s*<b>\s*50M\s*<\/b>\s*monthly pageviews/
      assert doc =~ ~r/Up to\s*<b>\s*20k\s*<\/b>\s*sites/
      assert doc =~ ~r/Up to\s*<b>\s*5k\s*<\/b>\s*hourly api requests/
      assert doc =~ ~r/The plan is priced at\s*<b>\s*€123\s*<\/b>\s*/
      assert doc =~ "per year"
    end

    test "preview changes links to :change_plan_preview action", %{conn: conn} do
      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      preview_changes_link = find(doc, "#preview-changes")
      assert text(preview_changes_link) == "Preview changes"

      assert text_of_attr(preview_changes_link, "href") ==
               ~p"/billing/change-plan/preview/#{@configured_enterprise_plan_paddle_plan_id}"
    end
  end

  describe "GET /billing/change-plan/preview/:plan_id" do
    setup [:create_user, :log_in]

    @tag :skip_extra_billing_run
    test "renders preview information about the plan change", %{conn: conn, user: user} do
      subscribe_to_plan(user, @v4_growth_plan)

      html_response =
        conn
        |> get(~p"/billing/change-plan/preview/#{@v4_business_plan}")
        |> html_response(200)

      assert html_response =~
               "Your card will be charged a pro-rated amount for the current billing period"

      assert html_response =~ "€-72.6"
      assert html_response =~ "Back"
      assert html_response =~ ~s[<a href="/billing/choose-plan"]
    end

    test "renders Paddle's preview of a Billing plan change", %{conn: conn, user: user} do
      subscribe_to_billing_plan(user, billing_plan(4, :growth, 10_000).billing_monthly_price_id)
      subscription = user |> team_of() |> subscription_of()
      new_plan = Plausible.Billing.Plans.find(@v4_business_plan)

      expect(Plausible.HTTPClient.Mock, :patch, fn url, _headers, params ->
        assert url ==
                 "https://sandbox-api.paddle.com/subscriptions/#{subscription.billing_subscription_id}/preview"

        assert json_map(params)["items"] == [
                 %{"price_id" => new_plan.billing_monthly_price_id, "quantity" => 1}
               ]

        {:ok,
         paddle_response(
           subscription
           |> paddle_subscription(new_plan.billing_monthly_price_id)
           |> Map.merge(%{
             "update_summary" => %{
               "result" => %{"action" => "charge", "amount" => "499", "currency_code" => "EUR"}
             },
             "recurring_transaction_details" => %{
               "totals" => %{"grand_total" => "1397", "currency_code" => "EUR"}
             }
           })
         )}
      end)

      html =
        conn
        |> get(~p"/billing/change-plan/preview/#{@v4_business_plan}")
        |> html_response(200)

      assert html =~ "€4.99"
      assert html =~ "€13.97"
      assert html =~ "1 Jan 2027"
      assert html =~ ~s[/billing/change-plan/#{@v4_business_plan}]
    end

    test "previews a change to an enterprise plan created in Paddle Billing", %{
      conn: conn,
      user: user
    } do
      subscribe_to_billing_plan(user, billing_plan(4, :growth, 10_000).billing_monthly_price_id)
      team = team_of(user)
      subscription = subscription_of(team)

      insert(:enterprise_plan,
        team: team,
        paddle_plan_id: nil,
        billing_product_id: "pro_ent",
        billing_price_id: "pri_ent"
      )

      expect(Plausible.HTTPClient.Mock, :patch, fn _url, _headers, params ->
        assert json_map(params)["items"] == [%{"price_id" => "pri_ent", "quantity" => 1}]

        {:ok,
         paddle_response(
           subscription
           |> paddle_subscription("pri_ent")
           |> Map.merge(%{
             "update_summary" => %{
               "result" => %{"action" => "charge", "amount" => "499", "currency_code" => "EUR"}
             },
             "recurring_transaction_details" => %{
               "totals" => %{"grand_total" => "1397", "currency_code" => "EUR"}
             }
           })
         )}
      end)

      html =
        conn
        |> get(~p"/billing/change-plan/preview/pro_ent")
        |> html_response(200)

      assert html =~ "€4.99"
      assert html =~ ~s[/billing/change-plan/pro_ent]
    end

    test "shows a Billing credit as a negative amount due now", %{conn: conn, user: user} do
      subscribe_to_billing_plan(user, billing_plan(4, :growth, 10_000).billing_monthly_price_id)
      subscription = user |> team_of() |> subscription_of()
      new_plan = Plausible.Billing.Plans.find(@v4_business_plan)

      expect(Plausible.HTTPClient.Mock, :patch, fn _url, _headers, _params ->
        {:ok,
         paddle_response(
           subscription
           |> paddle_subscription(new_plan.billing_monthly_price_id)
           |> Map.merge(%{
             "update_summary" => %{
               "result" => %{"action" => "credit", "amount" => "499", "currency_code" => "EUR"}
             },
             "recurring_transaction_details" => %{
               "totals" => %{"grand_total" => "898", "currency_code" => "EUR"}
             }
           })
         )}
      end)

      html =
        conn
        |> get(~p"/billing/change-plan/preview/#{@v4_business_plan}")
        |> html_response(200)

      assert html =~ "€-4.99"
      assert html =~ "€8.98"
    end

    test "flashes error and redirects to choose-plan page", %{conn: conn, user: user} do
      # choose-plan enforces at least 1 site, which implies team created, before allowing the user to upgrade
      new_site(owner: user)
      conn = get(conn, ~p"/billing/change-plan/preview/#{@v4_business_plan}")

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~
               "Something went wrong with loading your plan change information. Please try again, or contact us at support@plausible.io if the issue persists."

      assert redirected_to(conn) == ~p"/billing/choose-plan"
    end
  end

  describe "GET /upgrade-to-enterprise-plan (already subscribed to latest enterprise plan)" do
    setup [:create_user, :log_in, :configure_enterprise_plan]

    setup context do
      subscribe_enterprise(context, paddle_plan_id: @configured_enterprise_plan_paddle_plan_id)
    end

    test "renders contact note", %{conn: conn} do
      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      assert doc =~ "Looking to adjust your plan?"
      assert doc =~ "You're currently on a custom plan."

      assert LazyHTML.text(LazyHTML.from_document(doc)) =~
               "please contact us at hello@plausible.io"
    end
  end

  describe "GET /upgrade-to-enterprise-plan (manual subscription)" do
    setup [:create_user, :log_in, :create_team]

    @tag :ee_only
    test "renders contact note", %{conn: conn, team: team} do
      plan = insert(:enterprise_plan, team: team, billing_interval: :yearly)
      {:ok, _} = Plausible.Billing.create_manual_subscription(team, plan)

      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      assert doc =~ "Looking to adjust your plan?"
    end
  end

  describe "GET /upgrade-to-enterprise-plan (subscription past_due or paused)" do
    setup [:create_user, :log_in, :configure_enterprise_plan]

    test "redirects to /settings when past_due", %{conn: conn} = context do
      subscribe_enterprise(context, status: Subscription.Status.past_due())
      conn = get(conn, ~p"/billing/upgrade-to-enterprise-plan")
      assert redirected_to(conn) == ~p"/settings/billing/subscription"
    end

    test "redirects to /settings when paused", %{conn: conn} = context do
      subscribe_enterprise(context, status: Subscription.Status.paused())
      conn = get(conn, ~p"/billing/upgrade-to-enterprise-plan")
      assert redirected_to(conn) == ~p"/settings/billing/subscription"
    end
  end

  describe "GET /upgrade-to-enterprise-plan (deleted enterprise subscription)" do
    setup [:create_user, :log_in, :configure_enterprise_plan]

    setup do
      stub_billing_price("pri_123", "12300", "EUR")
      :ok
    end

    setup context do
      subscribe_enterprise(context,
        paddle_plan_id: @configured_enterprise_plan_paddle_plan_id,
        status: Subscription.Status.deleted()
      )

      context
    end

    test "displays the same content as for a user without a subscription", %{conn: conn} do
      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      assert doc =~ "Upgrade to Enterprise"
      assert doc =~ "prepared a custom enterprise plan for your account with the following limits"
      assert doc =~ "Questions?"
      assert doc =~ "Contact us"
      assert doc =~ "+ VAT if applicable"
      assert doc =~ "Click the button below to upgrade"
      assert doc =~ "Pay securely via Paddle"
    end

    test "still allows to subscribe back to the same plan", %{conn: conn} do
      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      assert doc =~ ~r/Up to\s*<b>\s*50M\s*<\/b>\s*monthly pageviews/
      assert doc =~ ~r/Up to\s*<b>\s*20k\s*<\/b>\s*sites/
      assert doc =~ ~r/Up to\s*<b>\s*5k\s*<\/b>\s*hourly api requests/
      assert doc =~ ~r/The plan is priced at\s*<b>\s*€123\s*<\/b>\s*/
      assert doc =~ "per year"
    end

    @tag :skip_extra_billing_run
    test "renders paddle button with the correct checkout params",
         %{conn: conn, user: user} do
      {:ok, team} = Plausible.Teams.get_by_owner(user)

      doc =
        conn
        |> get(~p"/billing/upgrade-to-enterprise-plan")
        |> html_response(200)

      assert %{
               "disableLogout" => true,
               "email" => user.email,
               "passthrough" => "ee:#{ee?()};user:#{user.id};team:#{team.id}",
               "product" => @configured_enterprise_plan_paddle_plan_id,
               "success" => ~p"/billing/upgrade-success",
               "theme" => "none"
             } == get_paddle_checkout_params(find(doc, "#paddle-button"))
    end
  end

  describe "GET /billing/portal/:destination" do
    setup [:create_user, :log_in]

    for {destination, url} <- [
          {"cancel_subscription", "https://example.com/cancel"},
          {"update_subscription_payment_method", "https://example.com/update"}
        ] do
      test "redirects to Billing portal for active Billing subscription for #{destination}", %{
        conn: conn,
        user: user
      } do
        plan = billing_plan(4, :growth, 10_000)
        subscribe_to_billing_plan(user, plan.billing_monthly_price_id)
        {:ok, team} = Plausible.Teams.get_by_owner(user)
        subscription = Plausible.Teams.Billing.get_subscription(team)

        expect(Plausible.HTTPClient.Mock, :post, fn url, _headers, params ->
          assert url ==
                   "https://sandbox-api.paddle.com/customers/#{team.billing_customer_id}/portal-sessions"

          assert json_map(params) == %{
                   "subscription_ids" => [subscription.billing_subscription_id]
                 }

          {:ok,
           %Finch.Response{
             status: 201,
             headers: [{"content-type", "application/json"}],
             body: %{
               "data" => %{
                 "urls" => %{
                   "subscriptions" => [
                     %{
                       "cancel_subscription" => "https://example.com/cancel",
                       "update_subscription_payment_method" => "https://example.com/update"
                     }
                   ]
                 }
               },
               "meta" => %{}
             }
           }}
        end)

        conn = get(conn, ~p"/billing/portal/#{unquote(destination)}")

        assert redirected_to(conn, 302) == unquote(url)
      end
    end

    test "redirects with error on failed API fetch", %{conn: conn, user: user} do
      plan = billing_plan(4, :growth, 10_000)
      subscribe_to_billing_plan(user, plan.billing_monthly_price_id)

      expect(Plausible.HTTPClient.Mock, :post, fn _url, _headers, _params ->
        {:error,
         Plausible.HTTPClient.Non200Error.new(%Finch.Response{
           status: 403,
           headers: [{"content-type", "application/json"}],
           body: %{"error" => %{"code" => "forbidden"}}
         })}
      end)

      conn = get(conn, ~p"/billing/portal/cancel_subscription")

      assert redirected_to(conn, 302) == ~p"/settings/billing/subscription"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Failed to make redirect"

      assert length(Sentry.Test.pop_sentry_reports()) == 1
    end

    @tag :skip_extra_billing_run
    test "redirects with error on Classic subscription", %{conn: conn, user: user} do
      subscribe_to_growth_plan(user)

      conn = get(conn, ~p"/billing/portal/cancel_subscription")

      assert redirected_to(conn, 302) == ~p"/settings/billing/subscription"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "No active subscription"
    end

    test "redirects with error on inactive subscription", %{conn: conn, user: user} do
      plan = billing_plan(4, :growth, 10_000)
      subscribe_to_billing_plan(user, plan.billing_monthly_price_id)
      {:ok, team} = Plausible.Teams.get_by_owner(user)
      subscription = Plausible.Teams.Billing.get_subscription(team)

      Plausible.Billing.PaddleBilling.Subscription
      |> Plausible.Repo.get_by!(billing_subscription_id: subscription.billing_subscription_id)
      |> Ecto.Changeset.change(status: :deleted)
      |> Plausible.Repo.update!()

      conn = get(conn, ~p"/billing/portal/cancel_subscription")

      assert redirected_to(conn, 302) == ~p"/settings/billing/subscription"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "No active subscription"
    end

    test "redirects with error on no subscription", %{conn: conn} do
      conn = get(conn, ~p"/billing/portal/cancel_subscription")

      assert redirected_to(conn, 302) == ~p"/settings/billing/subscription"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "No active subscription"
    end
  end

  describe "GET /billing/invoice/:transaction_id" do
    setup [:create_user, :log_in]

    test "redirects to invoice PDF when provided valid transaction ID", %{conn: conn, user: user} do
      plan = billing_plan(4, :growth, 10_000)
      subscribe_to_billing_plan(user, plan.billing_monthly_price_id)
      {:ok, team} = Plausible.Teams.get_by_owner(user)
      subscription = Plausible.Teams.Billing.get_subscription(team)

      transaction_id = "txn_123"
      transaction_url = "https://sandbox-api.paddle.com/transactions/#{transaction_id}"
      invoice_url = "https://sandbox-api.paddle.com/transactions/#{transaction_id}/invoice"

      expect(Plausible.HTTPClient.Mock, :get, fn ^transaction_url, _params ->
        {:ok,
         %Finch.Response{
           status: 200,
           headers: [{"content-type", "application/json"}],
           body: %{
             "data" => %{"subscription_id" => subscription.billing_subscription_id},
             "meta" => %{}
           }
         }}
      end)

      expect(Plausible.HTTPClient.Mock, :get, fn ^invoice_url, _headers, params ->
        assert json_map(params) == %{"disposition" => "inline"}

        {:ok,
         %Finch.Response{
           status: 200,
           headers: [{"content-type", "application/json"}],
           body: %{
             "data" => %{"url" => "https://example.com/invoice/someid123"},
             "meta" => %{}
           }
         }}
      end)

      conn = get(conn, ~p"/billing/invoice/#{transaction_id}")

      assert redirected_to(conn, 302) == "https://example.com/invoice/someid123"
    end

    test "redirects with error on failed API fetch during transaction validation", %{
      conn: conn,
      user: user
    } do
      plan = billing_plan(4, :growth, 10_000)
      subscribe_to_billing_plan(user, plan.billing_monthly_price_id)

      transaction_id = "txn_123"
      transaction_url = "https://sandbox-api.paddle.com/transactions/#{transaction_id}"

      expect(Plausible.HTTPClient.Mock, :get, fn ^transaction_url, _headers ->
        {:error,
         Plausible.HTTPClient.Non200Error.new(%Finch.Response{
           status: 403,
           headers: [{"content-type", "application/json"}],
           body: %{"error" => %{"code" => "forbidden"}}
         })}
      end)

      conn = get(conn, ~p"/billing/invoice/txn_123")

      assert redirected_to(conn, 302) == ~p"/settings/billing/subscription"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Failed to make redirect"

      assert length(Sentry.Test.pop_sentry_reports()) == 1
    end

    test "redirects with error on failed API fetch during invoice link retrieval", %{
      conn: conn,
      user: user
    } do
      plan = billing_plan(4, :growth, 10_000)
      subscribe_to_billing_plan(user, plan.billing_monthly_price_id)
      {:ok, team} = Plausible.Teams.get_by_owner(user)
      subscription = Plausible.Teams.Billing.get_subscription(team)

      transaction_id = "txn_123"
      transaction_url = "https://sandbox-api.paddle.com/transactions/#{transaction_id}"
      invoice_url = "https://sandbox-api.paddle.com/transactions/#{transaction_id}/invoice"

      expect(Plausible.HTTPClient.Mock, :get, fn ^transaction_url, _params ->
        {:ok,
         %Finch.Response{
           status: 200,
           headers: [{"content-type", "application/json"}],
           body: %{
             "data" => %{"subscription_id" => subscription.billing_subscription_id},
             "meta" => %{}
           }
         }}
      end)

      expect(Plausible.HTTPClient.Mock, :get, fn ^invoice_url, _headers, _params ->
        {:error,
         Plausible.HTTPClient.Non200Error.new(%Finch.Response{
           status: 403,
           headers: [{"content-type", "application/json"}],
           body: %{"error" => %{"code" => "forbidden"}}
         })}
      end)

      conn = get(conn, ~p"/billing/invoice/txn_123")

      assert redirected_to(conn, 302) == ~p"/settings/billing/subscription"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Failed to make redirect"

      assert length(Sentry.Test.pop_sentry_reports()) == 1
    end

    test "redirects with error on non-matching transaction", %{
      conn: conn,
      user: user
    } do
      plan = billing_plan(4, :growth, 10_000)
      subscribe_to_billing_plan(user, plan.billing_monthly_price_id)

      other_user = new_user()
      subscribe_to_billing_plan(other_user, plan.billing_monthly_price_id)
      {:ok, other_team} = Plausible.Teams.get_by_owner(other_user)
      other_subscription = Plausible.Teams.Billing.get_subscription(other_team)

      transaction_id = "txn_123"
      transaction_url = "https://sandbox-api.paddle.com/transactions/#{transaction_id}"

      expect(Plausible.HTTPClient.Mock, :get, fn ^transaction_url, _headers ->
        {:ok,
         %Finch.Response{
           status: 200,
           headers: [{"content-type", "application/json"}],
           body: %{
             "data" => %{"subscription_id" => other_subscription.billing_subscription_id},
             "meta" => %{}
           }
         }}
      end)

      conn = get(conn, ~p"/billing/invoice/txn_123")

      assert redirected_to(conn, 302) == ~p"/settings/billing/subscription"
      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~ "Failed to make redirect"

      assert length(Sentry.Test.pop_sentry_reports()) == 1
    end

    test "crashes on malicious transaction ID", %{conn: conn, user: user} do
      plan = billing_plan(4, :growth, 10_000)
      subscribe_to_billing_plan(user, plan.billing_monthly_price_id)

      assert_raise ArgumentError, ~r/Invalid path element/, fn ->
        get(conn, "/billing/invoice/..")
      end
    end
  end

  defp json_map(params), do: params |> Jason.encode!() |> Jason.decode!()

  defp paddle_subscription(subscription, price_id, opts \\ []) do
    price = %{
      "id" => price_id,
      "product_id" => Keyword.get(opts, :product_id, "pro_test"),
      "unit_price" => %{"amount" => "1900", "currency_code" => "USD"},
      "unit_price_overrides" => [],
      "billing_cycle" => %{"interval" => "month", "frequency" => 1}
    }

    Map.merge(Plausible.Billing.PaddleBilling.WebhookFixtures.subscription_data(), %{
      "id" => subscription.billing_subscription_id,
      "customer_id" => subscription.billing_customer_id,
      "next_billed_at" => "2027-01-01T10:00:00.000000Z",
      "items" => [Plausible.Billing.PaddleBilling.WebhookFixtures.item(%{"price" => price})]
    })
  end

  defp paddle_response(data) do
    %Finch.Response{
      status: 200,
      headers: [{"content-type", "application/json"}],
      body: %{"data" => data}
    }
  end

  defp stub_billing_price(price_id, amount, currency) do
    stub(Plausible.HTTPClient.Mock, :get, fn url, _headers ->
      assert url == "https://sandbox-api.paddle.com/prices/" <> price_id

      {:ok,
       %Finch.Response{
         status: 200,
         headers: [{"content-type", "application/json"}],
         body: %{
           "data" => %{
             "id" => price_id,
             "unit_price" => %{"amount" => amount, "currency_code" => currency}
           }
         }
       }}
    end)
  end

  defp configure_enterprise_plan(%{user: user}, attrs \\ []) do
    subscribe_to_enterprise_plan(user,
      paddle_plan_id: "123",
      billing_price_id: attrs[:billing_price_id],
      billing_interval: :yearly,
      monthly_pageview_limit: 50_000_000,
      site_limit: 20_000,
      hourly_api_request_limit: 5000,
      inserted_at: NaiveDateTime.utc_now() |> NaiveDateTime.shift(hour: 1),
      subscription?: false
    )

    :ok
  end

  defp subscribe_enterprise(%{user: user}, opts \\ []) do
    {paddle_plan_id, opts} = Keyword.pop(opts, :paddle_plan_id, "321")

    opts = Keyword.put_new(opts, :status, Subscription.Status.active())

    user = subscribe_to_plan(user, paddle_plan_id, opts)

    {:ok, user: user}
  end

  defp get_paddle_checkout_params(element) do
    with onclick <- text_of_attr(element, "onclick"),
         [[_, checkout_params_str]] <- Regex.scan(~r/Paddle\.Checkout\.open\((.*?)\)/, onclick),
         {:ok, checkout_params} <- Jason.decode(checkout_params_str) do
      checkout_params
    end
  end
end
