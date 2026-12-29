defmodule Plausible.Billing.PaddleClassic.Subscription do
  @moduledoc false

  use Ecto.Schema

  require Plausible.Billing.Subscription.Status

  import Ecto.Changeset

  alias Plausible.Billing
  alias Plausible.Billing.Subscription.Status

  @required_fields [
    :paddle_subscription_id,
    :paddle_plan_id,
    :update_url,
    :cancel_url,
    :status,
    :next_bill_amount,
    :next_bill_date,
    :currency_code
  ]

  @optional_fields [:last_bill_date]

  @type t() :: %__MODULE__{}

  schema "subscriptions" do
    field :paddle_subscription_id, :string
    field :paddle_plan_id, :string
    field :update_url, :string
    field :cancel_url, :string
    field :status, Ecto.Enum, values: Status.valid_statuses()
    field :next_bill_amount, :string
    field :next_bill_date, :date
    field :last_bill_date, :date
    field :currency_code, :string

    belongs_to :team, Plausible.Teams.Team

    timestamps()
  end

  def changeset(subscription, attrs \\ %{})

  def changeset(%Billing.Subscription{} = subscription, attrs) do
    subscription
    |> from_common()
    |> changeset(attrs)
  end

  def changeset(%__MODULE__{} = subscription, attrs) do
    subscription
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> unique_constraint(:paddle_subscription_id)
  end

  def create_changeset(team, attrs \\ %{}) do
    %__MODULE__{}
    |> changeset(attrs)
    |> put_assoc(:team, team)
  end

  @doc """
  Builds a subscription created manually from the CRM, outside of Paddle.

  There is no known price, so `next_bill_amount` is a `-1` placeholder and
  the UI doesn't present it. The subscription is considered paid today and
  renews in a year.
  """
  def manual_changeset(team, today \\ Date.utc_today()) do
    %__MODULE__{
      paddle_plan_id: Billing.Subscription.manual_plan_id(),
      status: Status.active(),
      currency_code: "XXX",
      next_bill_amount: "-1",
      last_bill_date: today,
      next_bill_date: Date.shift(today, year: 1)
    }
    |> change()
    |> put_assoc(:team, team)
  end

  @doc """
  Moves the paid period of a manual subscription forward by one year,
  after the customer has paid the next invoice.
  """
  def extend_manual_changeset(%Billing.Subscription{} = subscription) do
    subscription
    |> from_common()
    |> change(
      last_bill_date: subscription.next_bill_date,
      next_bill_date: Date.shift(subscription.next_bill_date, year: 1)
    )
  end

  defp from_common(common_sub) do
    data =
      common_sub
      |> Map.from_struct()
      |> Map.delete(:__meta__)

    struct(__MODULE__, data)
  end
end
