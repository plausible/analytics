defmodule Plausible.Billing do
  @moduledoc """
  Billing facade: manual subscriptions, plan change previews, enterprise plan lookup,
  price formatting and notice titles. Subscription lifecycle events coming from the payment
  provider are applied through `Plausible.Billing.SubscriptionState`.
  """
  use Plausible
  use Plausible.Repo

  alias Plausible.Auth

  alias Plausible.Billing.{
    EnterprisePlan,
    PaddleBilling,
    PaddleClassic,
    Plan,
    Plans,
    Subscription,
    Subscriptions,
    SubscriptionState
  }

  alias Plausible.Teams

  @team_lock_prefix "paddle_billing_team:"
  @user_lock_prefix "paddle_billing_user:"

  defmacro allowed_roles(), do: [:owner, :billing]

  @doc """
  Creates a subscription for a custom plan without Paddle checkout (for example, paid by bank transfer).

  The enterprise plan's `paddle_plan_id` is rewritten to a conventional
  `manual-subscription` ID, which is also what the subscription gets, so the two
  stay linked. `paddle_subscription_id` is left empty. See
  `PaddleClassic.Subscription.manual_changeset/2` for the remaining values.

  ## Limitations for creating a manual subscription:

  * Only the team's latest enterprise plan can be manually subscribed to
  * A team can only have one manual subscription
  * Teams with a resumable (active, past due or paused) Paddle subscription must have it cancelled first.
  * The enterprise plan must have yearly billing
  """
  def create_manual_subscription(team, %{id: plan_id} = enterprise_plan) do
    subscription =
      Repo.one(from s in Subscription, where: s.team_id == ^team.id)

    already_manual? = Subscription.manual_subscription?(subscription)

    already_subscriber? =
      Subscriptions.resumable?(subscription) and subscription.paddle_plan_id != "free_10k"

    latest_plan? = match?(%{id: ^plan_id}, latest_enterprise_plan(team))

    cond do
      already_manual? -> {:error, :already_manual}
      already_subscriber? -> {:error, :active_subscription}
      not latest_plan? -> {:error, :not_latest_plan}
      enterprise_plan.billing_interval != :yearly -> {:error, :not_yearly}
      true -> do_create_manual_subscription(team, enterprise_plan)
    end
  end

  defp do_create_manual_subscription(team, enterprise_plan) do
    Repo.transaction(fn ->
      with {:ok, _plan} <-
             Repo.update(EnterprisePlan.manual_subscription_changeset(enterprise_plan)),
           {:ok, subscription} <- Repo.insert(PaddleClassic.Subscription.manual_changeset(team)) do
        SubscriptionState.apply_subscription_state(subscription)
      else
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  @doc """
  Extends a manual subscription by one year, counted from the end of the
  current paid period.
  """
  def extend_manual_subscription(team) do
    subscription = Repo.one(from s in Subscription, where: s.team_id == ^team.id)

    if Subscription.manual_subscription?(subscription) and subscription.type == :classic do
      Repo.transaction(fn ->
        case Repo.update(PaddleClassic.Subscription.extend_manual_changeset(subscription)) do
          {:ok, subscription} -> SubscriptionState.apply_subscription_state(subscription)
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end)
    else
      {:error, :not_manual}
    end
  end

  def get_invoices(subscription) do
    with {:ok, classic_invoices} <- get_classic_invoices(subscription),
         {:ok, billing_invoices} <- get_billing_invoices(subscription) do
      {:ok, billing_invoices ++ classic_invoices}
    end
  end

  defp get_classic_invoices(subscription) do
    case PaddleClassic.api().get_invoices(subscription) do
      {:ok, data} ->
        {:ok, Enum.map(data, &parse_classic_invoice/1)}

      {:error, :request_failed} ->
        {:error, :request_failed}
    end
  end

  defp get_billing_invoices(nil) do
    {:ok, []}
  end

  defp get_billing_invoices(%{billing_subscription_id: nil}) do
    {:ok, []}
  end

  defp get_billing_invoices(subscription) do
    case PaddleBilling.api().get_invoices(subscription.billing_subscription_id) do
      {:ok, data} ->
        {:ok, Enum.map(data, &parse_billing_invoice/1)}

      {:error, reason} ->
        Sentry.capture_message("Failed to retrieve invoices from Paddle Billing",
          extra: %{
            extra: inspect(reason),
            billing_subscription_id: subscription.billing_subscription_id
          }
        )

        {:error, :request_failed}
    end
  end

  defp parse_classic_invoice(entry) do
    date =
      entry["payout_date"]
      |> Date.from_iso8601!()
      |> Calendar.strftime("%b %-d, %Y")

    amount = (entry["amount"] / 1) |> :erlang.float_to_binary(decimals: 2)
    currency_code = entry["currency"]
    price = Money.new!(currency_code, amount)

    %{
      date: date,
      price: format_price(price, no_fraction_if_integer?: false),
      url: entry["receipt_url"]
    }
  end

  defp parse_billing_invoice(entry) do
    date =
      entry["billed_at"]
      |> NaiveDateTime.from_iso8601!()
      |> Calendar.strftime("%b %-d, %Y")

    amount =
      (String.to_integer(entry["details"]["payout_totals"]["total"]) / 100)
      |> :erlang.float_to_binary(decimals: 2)

    currency_code = entry["currency_code"]
    price = Money.new!(currency_code, amount)

    %{
      date: date,
      price: format_price(price, no_fraction_if_integer?: false),
      transaction_id: entry["id"]
    }
  end

  @doc """
  Returns the team's most recently created enterprise plan, or `nil` if it has none.
  """
  def latest_enterprise_plan(team) do
    Repo.one(
      from(ep in Plausible.Billing.EnterprisePlan,
        where: ep.team_id == ^team.id,
        order_by: [desc: ep.inserted_at, desc: ep.id],
        limit: 1
      )
    )
  end

  @doc """
  Returns the Paddle Billing price that a plan ID from the plan picker stands
  for. The plan ID is the Paddle Classic product ID of a standard plan, or the
  `paddle_plan_id` or the `billing_product_id` of one of the team's enterprise
  plans.
  """
  @spec billing_price_id(pos_integer(), String.t()) ::
          {:ok, String.t()} | {:error, :no_billing_price}
  def billing_price_id(team_id, plan_id) do
    case Plans.find(plan_id) || team_enterprise_plan(team_id, plan_id) do
      %Plan{monthly_product_id: ^plan_id, billing_monthly_price_id: id} when is_binary(id) ->
        {:ok, id}

      %Plan{yearly_product_id: ^plan_id, billing_yearly_price_id: id} when is_binary(id) ->
        {:ok, id}

      %EnterprisePlan{billing_price_id: id} when is_binary(id) ->
        {:ok, id}

      _ ->
        {:error, :no_billing_price}
    end
  end

  defp team_enterprise_plan(nil, _plan_id), do: nil

  defp team_enterprise_plan(team_id, plan_id) do
    Repo.one(
      from(ep in EnterprisePlan,
        where:
          ep.team_id == ^team_id and
            (ep.paddle_plan_id == ^plan_id or ep.billing_product_id == ^plan_id),
        order_by: [desc: ep.inserted_at, desc: ep.id],
        limit: 1
      )
    )
  end

  def change_plan_preview(%Subscription{type: :billing} = subscription, new_plan_id) do
    with {:ok, price_id} <- billing_price_id(subscription.team_id, new_plan_id),
         {:ok, preview} <-
           PaddleBilling.api().preview_subscription_price_change(
             subscription.billing_subscription_id,
             price_id
           ) do
      {:ok, billing_preview_info(preview, new_plan_id)}
    end
  end

  def change_plan_preview(subscription, new_plan_id) do
    case PaddleClassic.api().update_subscription_preview(
           subscription.paddle_subscription_id,
           new_plan_id
         ) do
      {:ok, response} ->
        {:ok, response}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec lock_team_or_user({:team | :user, pos_integer()} | Teams.Team.t() | Auth.User.t()) :: :ok
  def lock_team_or_user(team_or_user) do
    id =
      case team_or_user do
        {_, id} when is_integer(id) and id > 0 -> id
        %{id: id} when is_integer(id) and id > 0 -> id
      end

    prefix =
      case team_or_user do
        {:team, _} -> @team_lock_prefix
        %Teams.Team{} -> @team_lock_prefix
        {:user, _} -> @user_lock_prefix
        %Auth.User{} -> @user_lock_prefix
      end

    lock_id = prefix <> to_string(id)

    Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", [lock_id])

    :ok
  end

  # Same shape as the Paddle Classic preview, which the preview page renders.
  # A credit shows as a negative amount due now.
  defp billing_preview_info(preview, plan_id) do
    %{"action" => action, "amount" => amount, "currency_code" => currency} =
      preview["update_summary"]["result"]

    due_now = to_major_units(amount, currency)
    due_now = if action == "credit", do: Decimal.negate(due_now), else: due_now
    next_amount = preview["recurring_transaction_details"]["totals"]["grand_total"]
    {:ok, next_billed_at, _offset} = DateTime.from_iso8601(preview["next_billed_at"])

    %{
      "plan_id" => plan_id,
      "immediate_payment" => %{
        "amount" => Decimal.to_string(due_now, :normal),
        "currency" => currency,
        "date" => Date.to_iso8601(Date.utc_today())
      },
      "next_payment" => %{
        "amount" => next_amount |> to_major_units(currency) |> Decimal.to_string(:normal),
        "date" => next_billed_at |> DateTime.to_date() |> Date.to_iso8601()
      }
    }
  end

  defp to_major_units(amount, currency) do
    digits = Cldr.Currency.currency_for_code!(currency).digits

    amount
    |> Decimal.new()
    |> Decimal.div(Integer.pow(10, digits))
    |> Decimal.round(digits)
  end

  @spec format_price(Money.t(), Keyword.t()) :: String.t()
  def format_price(money, opts \\ []) do
    no_fraction_if_integer? = Keyword.get(opts, :no_fraction_if_integer?, true)
    Money.to_string!(money, fractional_digits: 2, no_fraction_if_integer: no_fraction_if_integer?)
  end

  def cancelled_subscription_notice_dismiss_id(id) do
    "subscription_cancelled__#{id}"
  end

  def dashboard_locked_notice_title(), do: "Dashboard locked"
  def active_grace_period_notice_title(), do: "You have outgrown your Plausible subscription tier"
  def subscription_cancelled_notice_title(), do: "Subscription cancelled"
  def subscription_past_due_notice_title(), do: "Payment failed"
  def subscription_paused_notice_title(), do: "Subscription paused"
  def pending_site_ownerships_notice_title(), do: "Pending ownership transfers"
end
