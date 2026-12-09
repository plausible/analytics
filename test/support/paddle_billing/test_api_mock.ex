defmodule Plausible.Billing.PaddleBilling.TestApiMock do
  @moduledoc false

  alias Plausible.Billing.PaddleBilling.Api

  defdelegate create_price(product_id, description, opts), to: Api

  defdelegate update_price(price_id, opts \\ []), to: Api

  defdelegate create_product(name, custom_data, opts \\ []), to: Api

  defdelegate update_product(product_id, opts \\ []), to: Api

  defdelegate list_products(type \\ :all), to: Api

  defdelegate preview_subscription_price_change(subscription_id, price_id), to: Api

  defdelegate change_subscription_price(subscription_id, price_id), to: Api

  defdelegate create_portal_session(billing_customer_id, billing_subscription_id), to: Api

  def get_invoices(_), do: {:ok, []}

  def get_invoice(transaction_id),
    do: {:ok, %{url: "https://example.com/invoice/#{transaction_id}"}}
end
