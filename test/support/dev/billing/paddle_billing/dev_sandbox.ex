defmodule Plausible.Billing.PaddleBilling.DevSandbox do
  @moduledoc """
  Paddle Billing sandbox calls used by dev subscriptions. Creates real
  sandbox customers, transactions and subscriptions, and reads back the
  events Paddle sends for them.
  """

  use Plausible

  on_ee do
    alias Plausible.Billing.PaddleBilling
    alias Plausible.HTTPClient
    alias Plausible.HTTPClient.Non200Error

    @poll_attempts 15
    @poll_interval_ms 1_000

    @doc """
    Creates a customer, or returns the one with this email. Manually
    collected transactions need a customer with a name.
    """
    def create_customer(email, name) do
      case post("/customers", %{email: email, name: name}) do
        {:ok, %{"id" => id}} ->
          {:ok, id}

        {:error, %{"code" => "customer_already_exists", "detail" => detail} = error} ->
          case Regex.run(~r/ctm_[a-z0-9]+/, detail) do
            [id] -> set_customer_name(id, name)
            nil -> {:error, error}
          end

        error ->
          error
      end
    end

    def set_customer_name(id, name) do
      with {:ok, _customer} <- patch("/customers/#{id}", %{name: name}) do
        {:ok, id}
      end
    end

    def create_address(customer_id) do
      with {:ok, %{"id" => id}} <-
             post("/customers/#{customer_id}/addresses", %{
               country_code: "US",
               postal_code: "10001",
               region: "NY",
               city: "New York",
               first_line: "1 Main St"
             }) do
        {:ok, id}
      end
    end

    @doc """
    Creates a manually collected transaction and marks it billed. Paddle then
    creates the subscription, with the transaction's `custom_data`.
    """
    def create_billed_transaction(customer_id, address_id, price_id, custom_data) do
      with {:ok, %{"id" => id}} <-
             post("/transactions", %{
               items: [%{price_id: price_id, quantity: 1}],
               customer_id: customer_id,
               address_id: address_id,
               collection_mode: "manual",
               billing_details: %{payment_terms: %{interval: "day", frequency: 14}},
               custom_data: custom_data
             }) do
        patch("/transactions/#{id}", %{status: "billed"})
      end
    end

    def get_subscription(id), do: get("/subscriptions/#{id}")

    def pause(id), do: post("/subscriptions/#{id}/pause", %{effective_from: "immediately"})

    def resume(id), do: post("/subscriptions/#{id}/resume", %{effective_from: "immediately"})

    def cancel(id, effective_from),
      do: post("/subscriptions/#{id}/cancel", %{effective_from: effective_from})

    @doc """
    Waits for the active subscription that a billed transaction of the team
    created after `since`.
    """
    def await_subscription(customer_id, team_id, since) do
      poll(fn ->
        with {:ok, subscriptions} <-
               get("/subscriptions?customer_id=#{customer_id}&status=active") do
          Enum.find(subscriptions, fn subscription ->
            subscription["custom_data"]["team_id"] == team_id and
              not DateTime.before?(parse!(subscription["created_at"]), since)
          end)
        end
      end)
    end

    @doc """
    Waits for the latest `event_type` notification about the subscription,
    sent after `since`. Paddle only keeps notifications for events that a
    notification destination is subscribed to.
    """
    def await_event(event_type, subscription_id, since) do
      query = URI.encode_query(%{from: DateTime.to_iso8601(since), per_page: 200})

      poll(fn ->
        with {:ok, notifications} <- get("/notifications?#{query}") do
          notifications
          |> Enum.map(& &1["payload"])
          |> Enum.filter(
            &(&1["event_type"] == event_type and &1["data"]["id"] == subscription_id)
          )
          |> Enum.max_by(&parse!(&1["occurred_at"]), DateTime, fn -> nil end)
        end
      end)
    end

    defp poll(fun, attempt \\ 1) do
      case fun.() do
        {:error, _} = error ->
          error

        nil when attempt < @poll_attempts ->
          Process.sleep(@poll_interval_ms)
          poll(fun, attempt + 1)

        nil ->
          {:error, :timeout}

        found ->
          {:ok, found}
      end
    end

    defp parse!(datetime) do
      {:ok, parsed, _} = DateTime.from_iso8601(datetime)
      parsed
    end

    defp get(path), do: HTTPClient.get(url(path), headers()) |> unwrap()
    defp post(path, params), do: HTTPClient.post(url(path), headers(), params) |> unwrap()
    defp patch(path, params), do: HTTPClient.patch(url(path), headers(), params) |> unwrap()

    defp unwrap({:ok, %Finch.Response{body: %{"data" => data}}}), do: {:ok, data}

    defp unwrap({:error, %Non200Error{reason: %Finch.Response{body: %{"error" => error}}}}),
      do: {:error, error}

    defp unwrap({:error, error}), do: {:error, error}

    defp url(path), do: PaddleBilling.Api.api_domain() <> path

    defp headers() do
      api_key = Application.fetch_env!(:plausible, :paddle_billing)[:api_key]

      [
        {"authorization", "Bearer #{api_key}"},
        {"content-type", "application/json"},
        {"accept", "application/json"}
      ]
    end
  end
end
