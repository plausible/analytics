defmodule Plausible.Billing.PaddleBilling do
  @moduledoc """
  Entry point to the Paddle Billing integration: the HTTP client, webhook
  handling and the mix tasks that talk to Billing API all live under this namespace.
  """

  @doc """
  Returns the configured Paddle Billing API client module. Swapped for
  mocks in dev, test and e2e environments.
  """
  def api(), do: Application.fetch_env!(:plausible, :paddle_billing_api)

  @doc """
  Returns the secret key of the notification destination, used to verify
  webhook signatures.
  """
  def webhook_secret(), do: Application.get_env(:plausible, :paddle_billing)[:webhook_secret]

  @doc """
  Returns the client-side token that Paddle.js uses to open the checkout.
  """
  def client_token(), do: Application.get_env(:plausible, :paddle_billing)[:client_token]

  @doc """
  Returns true when the API and the checkout use the Paddle sandbox.
  """
  def sandbox_mode?(), do: Application.get_env(:plausible, :paddle_billing)[:sandbox_mode] == true
end
