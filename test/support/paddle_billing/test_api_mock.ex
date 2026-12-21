defmodule Plausible.Billing.PaddleBilling.TestApiMock do
  @moduledoc false

  alias Plausible.Billing.PaddleBilling.Api

  defdelegate create_price(product_id, description, opts), to: Api

  defdelegate update_price(price_id, opts \\ []), to: Api

  defdelegate get_price(price_id), to: Api

  defdelegate create_product(name, custom_data, opts \\ []), to: Api

  defdelegate update_product(product_id, opts \\ []), to: Api

  defdelegate list_products(type \\ :all), to: Api

  defdelegate preview_subscription_price_change(subscription_id, price_id), to: Api

  defdelegate change_subscription_price(subscription_id, price_id), to: Api

  defdelegate create_portal_session(billing_customer_id, billing_subscription_id), to: Api

  def get_invoices("sub_passthrough_" <> _ = subscription_id),
    do: Api.get_invoices(subscription_id)

  def get_invoices(subscription_id) do
    case subscription_id do
      "invalid_subscription_id" ->
        {:error, :request_failed}

      _ ->
        {:ok,
         [
           %{
             "id" => "txn_123",
             "billed_at" => "2026-12-02T10:24:01.163479Z",
             "currency_code" => "EUR",
             "details" => %{"payout_totals" => %{"total" => "16000"}}
           }
         ]}
    end
  end

  defdelegate get_invoice(subscription_id, transaction_id), to: Api
end
