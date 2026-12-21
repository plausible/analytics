defmodule Plausible.Billing.PaddleBilling.EnterprisePlans do
  @moduledoc """
  Keeps enterprise plans in sync with Paddle Billing.

  Every enterprise plan has its own Billing product, with one active price.
  The product's custom data holds the plan's limits. The price is single
  currency, with the plan's billing interval.

  When the price, its currency or the billing interval changes, a new price
  replaces the old one, because a price's amount applies to the subscriptions
  that use it. The old price is archived, so it can't be bought anymore.
  A subscriber keeps paying the old price until their plan changes.
  """

  use Plausible.Repo

  alias Plausible.Billing.EnterprisePlan
  alias Plausible.Billing.PaddleBilling

  @spec create(Plausible.Teams.Team.t(), map(), Money.t()) ::
          {:ok, EnterprisePlan.t()} | {:error, Ecto.Changeset.t() | any()}
  def create(team, attrs, price) do
    Repo.transact(fn ->
      with {:ok, plan} <- insert_draft(team, attrs),
           {:ok, product} <- create_product(plan),
           {:ok, billing_price} <- create_price(product["id"], plan, price) do
        plan
        |> EnterprisePlan.billing_ids_changeset(product["id"], billing_price["id"])
        |> Repo.update()
      end
    end)
  end

  @spec update(EnterprisePlan.t(), map(), Money.t()) ::
          {:ok, EnterprisePlan.t()} | {:error, Ecto.Changeset.t() | any()}
  def update(plan, attrs, price) do
    Repo.transact(fn ->
      with {:ok, plan} <- plan |> EnterprisePlan.update_changeset(attrs) |> Repo.update(),
           plan = Repo.preload(plan, :team),
           {:ok, _product} <- update_product(plan),
           {:ok, current_price} <- PaddleBilling.api().get_price(plan.billing_price_id) do
        if same_price?(current_price, price, plan.billing_interval) do
          {:ok, plan}
        else
          replace_price(plan, price)
        end
      end
    end)
  end

  @doc """
  Returns the price of the plan's active Billing price.
  """
  @spec current_price(EnterprisePlan.t()) :: {:ok, Money.t()} | {:error, any()}
  def current_price(plan) do
    with {:ok, billing_price} <- PaddleBilling.api().get_price(plan.billing_price_id) do
      {:ok, to_money(billing_price)}
    end
  end

  @doc false
  def product_name(plan) do
    team_identifier_prefix = String.slice(plan.team.identifier, 0, 8)

    "Plausible Enterprise - #{plan.team.name} (#{team_identifier_prefix})"
  end

  @doc false
  def product_data(plan) do
    %{
      "canonical_enterprise_plan" =>
        Map.take(plan, [
          :paddle_plan_id,
          :billing_interval,
          :monthly_pageview_limit,
          :site_limit,
          :team_member_limit,
          :hourly_api_request_limit,
          :features
        ])
    }
  end

  # Internal, like the standard price descriptions
  @doc false
  def price_description(%EnterprisePlan{paddle_plan_id: nil} = plan) do
    "[enterprise] #{plan.billing_interval} (Plan #{plan.id})"
  end

  def price_description(plan) do
    "[enterprise] #{plan.billing_interval} (Classic plan #{plan.paddle_plan_id})"
  end

  @doc false
  def price_data(plan) do
    %{"paddle_classic_plan_id" => plan.paddle_plan_id}
  end

  defp insert_draft(team, attrs) do
    %EnterprisePlan{team_id: team.id}
    |> EnterprisePlan.billing_draft_changeset(attrs)
    |> Repo.insert()
    |> case do
      {:ok, plan} -> {:ok, %{plan | team: team}}
      error -> error
    end
  end

  defp create_product(plan) do
    PaddleBilling.api().create_product(product_name(plan), product_data(plan), enterprise?: true)
  end

  defp update_product(plan) do
    PaddleBilling.api().update_product(plan.billing_product_id,
      name: product_name(plan),
      custom_data: product_data(plan),
      enterprise?: true
    )
  end

  defp create_price(product_id, plan, price) do
    PaddleBilling.api().create_price(product_id, price_description(plan),
      interval: plan.billing_interval,
      price: price,
      custom_data: price_data(plan)
    )
  end

  defp replace_price(plan, price) do
    with {:ok, billing_price} <- create_price(plan.billing_product_id, plan, price),
         {:ok, _} <- PaddleBilling.api().update_price(plan.billing_price_id, status: "archived") do
      plan
      |> EnterprisePlan.billing_ids_changeset(plan.billing_product_id, billing_price["id"])
      |> Repo.update()
    end
  end

  defp same_price?(billing_price, price, interval) do
    Money.equal?(to_money(billing_price), price) and
      billing_price["billing_cycle"]["interval"] == paddle_interval(interval)
  end

  defp paddle_interval(:monthly), do: "month"
  defp paddle_interval(:yearly), do: "year"

  defp to_money(%{"unit_price" => %{"amount" => amount, "currency_code" => currency}}) do
    Money.from_integer(String.to_integer(amount), currency)
  end
end
