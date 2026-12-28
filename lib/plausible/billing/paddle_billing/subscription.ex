defmodule Plausible.Billing.PaddleBilling.Subscription do
  @moduledoc """
  Schema representing Paddle Billing subscription.

  Only at most a single subscription can exist per team, at all times.
  """

  use Ecto.Schema

  alias Plausible.Billing.Subscription.Status

  import Ecto.Changeset

  @required_fields [
    :billing_subscription_id,
    :billing_customer_id,
    :billing_product_id,
    :billing_price_id,
    :billing_interval,
    :next_bill_amount,
    :next_bill_date,
    :currency_code,
    :status,
    :collection_mode
  ]

  @optional_fields [:legacy_paddle_subscription_id, :last_bill_date]

  schema "billing_subscriptions" do
    field :billing_subscription_id, :string
    field :billing_customer_id, :string
    field :billing_product_id, :string
    field :billing_price_id, :string
    field :legacy_paddle_subscription_id, :string
    field :billing_interval, Ecto.Enum, values: [:monthly, :yearly]
    field :next_bill_amount, :string
    field :next_bill_date, :date
    field :last_bill_date, :date
    field :currency_code, :string
    field :status, Ecto.Enum, values: Status.valid_statuses()
    field :collection_mode, Ecto.Enum, values: [:automatic, :manual], default: :automatic

    belongs_to :team, Plausible.Teams.Team

    timestamps()
  end

  @spec fields() :: [atom()]
  def fields(), do: @required_fields ++ @optional_fields

  def changeset(subscription, attrs) do
    subscription
    |> cast(attrs, fields())
    |> validate_required(@required_fields)
    |> unique_constraint(:billing_subscription_id)
    |> unique_constraint(:team_id)
  end
end
