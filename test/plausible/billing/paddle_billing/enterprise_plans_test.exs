defmodule Plausible.Billing.PaddleBilling.EnterprisePlansTest do
  use Plausible.DataCase, async: true

  @moduletag :ee_only

  import Mox

  alias Plausible.Billing.EnterprisePlan
  alias Plausible.Billing.PaddleBilling.EnterprisePlans

  setup :verify_on_exit!

  @attrs %{
    "billing_interval" => "yearly",
    "monthly_pageview_limit" => "20000000",
    "site_limit" => "1000",
    "team_member_limit" => "30",
    "hourly_api_request_limit" => "1000",
    "features" => ["stats_api", "sites_api"]
  }

  setup do
    {:ok, team} = Plausible.Teams.get_or_create(new_user())
    {:ok, team: team}
  end

  describe "create/3" do
    test "creates a product and a price in Paddle Billing and stores their IDs", %{team: team} do
      stub_create(self())

      assert {:ok, plan} = EnterprisePlans.create(team, @attrs, Money.new(:EUR, "1088.00"))

      assert %EnterprisePlan{
               paddle_plan_id: nil,
               billing_product_id: "pro_new",
               billing_price_id: "pri_new",
               billing_interval: :yearly,
               monthly_pageview_limit: 20_000_000
             } = Repo.reload!(plan)

      assert_received {:post, "https://sandbox-api.paddle.com/products", product}

      assert product.name ==
               "Plausible Enterprise - #{team.name} (#{String.slice(team.identifier, 0, 8)})"

      assert product.tax_category == "saas"
      assert product.custom_data["enterprise"] == true

      assert %{monthly_pageview_limit: 20_000_000, site_limit: 1000} =
               product.custom_data["canonical_enterprise_plan"]

      assert_received {:post, "https://sandbox-api.paddle.com/prices", price}

      assert %{
               product_id: "pro_new",
               description: "[enterprise] yearly (Plan " <> _,
               unit_price: %{amount: "108800", currency_code: :EUR},
               unit_price_overrides: [],
               billing_cycle: %{interval: "year", frequency: 1}
             } = price
    end

    test "keeps the Classic plan ID when given", %{team: team} do
      stub_create(self())

      assert {:ok, plan} =
               EnterprisePlans.create(
                 team,
                 Map.put(@attrs, "paddle_plan_id", "123456"),
                 Money.new(:USD, "100")
               )

      assert plan.paddle_plan_id == "123456"
      assert_received {:post, "https://sandbox-api.paddle.com/prices", price}
      assert price.description == "[enterprise] yearly (Classic plan 123456)"
    end

    test "stores nothing when Paddle Billing fails", %{team: team} do
      stub(Plausible.HTTPClient.Mock, :post, fn
        "https://sandbox-api.paddle.com/products", _headers, _params ->
          {:ok, ok_response(%{"data" => %{"id" => "pro_new"}}, 201)}

        "https://sandbox-api.paddle.com/prices", _headers, _params ->
          {:error,
           %Plausible.HTTPClient.Non200Error{
             reason: %Finch.Response{status: 400, body: %{"error" => %{"code" => "bad_request"}}}
           }}
      end)

      assert {:error, %{"code" => "bad_request"}} =
               EnterprisePlans.create(team, @attrs, Money.new(:EUR, "1088.00"))

      refute Repo.exists?(EnterprisePlan)
    end

    test "calls nothing when the limits are invalid", %{team: team} do
      assert {:error, %Ecto.Changeset{} = changeset} =
               EnterprisePlans.create(
                 team,
                 Map.delete(@attrs, "site_limit"),
                 Money.new(:EUR, "1088.00")
               )

      assert changeset.errors[:site_limit]
      refute Repo.exists?(EnterprisePlan)
    end
  end

  describe "update/3" do
    setup %{team: team} do
      plan =
        insert(:enterprise_plan,
          team: team,
          paddle_plan_id: nil,
          billing_interval: :yearly,
          billing_product_id: "pro_1",
          billing_price_id: "pri_1"
        )

      {:ok, plan: plan}
    end

    test "updates the product and keeps the price when it doesn't change", %{plan: plan} do
      stub_update(self(), price("pri_1", "108800", "EUR", "year"))

      assert {:ok, updated} =
               EnterprisePlans.update(plan, %{"site_limit" => "2000"}, Money.new(:EUR, "1088.00"))

      assert %{site_limit: 2000, billing_price_id: "pri_1"} = Repo.reload!(updated)

      assert_received {:patch, "https://sandbox-api.paddle.com/products/pro_1", product}
      assert %{site_limit: 2000} = product.custom_data["canonical_enterprise_plan"]

      refute_received {:post, _, _}
      refute_received {:patch, "https://sandbox-api.paddle.com/prices/" <> _, _}
    end

    test "replaces the price when the amount changes and archives the old one", %{plan: plan} do
      stub_update(self(), price("pri_1", "108800", "EUR", "year"))

      assert {:ok, updated} = EnterprisePlans.update(plan, %{}, Money.new(:EUR, "999.00"))

      assert Repo.reload!(updated).billing_price_id == "pri_new"

      assert_received {:post, "https://sandbox-api.paddle.com/prices", price}

      assert %{product_id: "pro_1", unit_price: %{amount: "99900", currency_code: :EUR}} =
               price

      assert_received {:patch, "https://sandbox-api.paddle.com/prices/pri_1",
                       %{status: "archived"}}
    end

    test "replaces the price when the currency or the interval changes", %{plan: plan} do
      stub_update(self(), price("pri_1", "108800", "EUR", "year"))

      assert {:ok, _} = EnterprisePlans.update(plan, %{}, Money.new(:USD, "1088.00"))

      assert_received {:post, "https://sandbox-api.paddle.com/prices",
                       %{unit_price: %{currency_code: :USD}}}

      plan = Repo.reload!(plan)
      stub_update(self(), price(plan.billing_price_id, "108800", "USD", "year"))

      assert {:ok, _} =
               EnterprisePlans.update(
                 plan,
                 %{"billing_interval" => "monthly"},
                 Money.new(:USD, "1088.00")
               )

      assert_received {:post, "https://sandbox-api.paddle.com/prices",
                       %{billing_cycle: %{interval: "month"}}}
    end
  end

  describe "current_price/1" do
    test "returns the amount and the currency of the plan's price", %{team: team} do
      plan =
        insert(:enterprise_plan,
          team: team,
          billing_product_id: "pro_1",
          billing_price_id: "pri_1"
        )

      stub(Plausible.HTTPClient.Mock, :get, fn "https://sandbox-api.paddle.com/prices/pri_1", _ ->
        {:ok, ok_response(%{"data" => price("pri_1", "108800", "EUR", "year")})}
      end)

      assert {:ok, price} = EnterprisePlans.current_price(plan)
      assert Money.equal?(price, Money.new(:EUR, "1088.00"))
    end
  end

  defp stub_create(test_pid) do
    stub(Plausible.HTTPClient.Mock, :post, fn
      "https://sandbox-api.paddle.com/products" = url, _headers, params ->
        send(test_pid, {:post, url, params})
        {:ok, ok_response(%{"data" => %{"id" => "pro_new"}}, 201)}

      "https://sandbox-api.paddle.com/prices" = url, _headers, params ->
        send(test_pid, {:post, url, params})
        {:ok, ok_response(%{"data" => %{"id" => "pri_new"}}, 201)}
    end)
  end

  defp stub_update(test_pid, current_price) do
    stub_create(test_pid)

    stub(Plausible.HTTPClient.Mock, :get, fn "https://sandbox-api.paddle.com/prices/" <> _, _ ->
      {:ok, ok_response(%{"data" => current_price})}
    end)

    stub(Plausible.HTTPClient.Mock, :patch, fn url, _headers, params ->
      send(test_pid, {:patch, url, params})
      {:ok, ok_response(%{"data" => %{"id" => url |> String.split("/") |> List.last()}})}
    end)
  end

  defp price(id, amount, currency, interval) do
    %{
      "id" => id,
      "unit_price" => %{"amount" => amount, "currency_code" => currency},
      "billing_cycle" => %{"interval" => interval, "frequency" => 1}
    }
  end

  defp ok_response(body, status \\ 200) do
    %Finch.Response{status: status, headers: [{"content-type", "application/json"}], body: body}
  end
end
