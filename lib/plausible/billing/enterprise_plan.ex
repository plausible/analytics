defmodule Plausible.Billing.EnterprisePlan do
  use Ecto.Schema
  import Ecto.Changeset

  @type t() :: %__MODULE__{}

  @required_fields [
    :team_id,
    :billing_interval,
    :monthly_pageview_limit,
    :hourly_api_request_limit,
    :site_limit,
    :features,
    :team_member_limit
  ]

  @optional_fields [
    :paddle_plan_id,
    :billing_product_id,
    :billing_price_id
  ]

  schema "enterprise_plans" do
    field :paddle_plan_id, :string
    field :billing_product_id, :string
    field :billing_price_id, :string
    field :billing_interval, Ecto.Enum, values: [:monthly, :yearly]
    field :monthly_pageview_limit, :integer
    field :site_limit, :integer
    field :team_member_limit, Plausible.Billing.Ecto.Limit
    field :features, {:array, Plausible.Billing.Ecto.Feature}, default: []
    field :hourly_api_request_limit, :integer
    field :managed_proxy_price_modifier, :boolean, default: false, virtual: true

    belongs_to :team, Plausible.Teams.Team

    timestamps()
  end

  @max round(:math.pow(2, 31))

  def create_changeset(model, attrs \\ %{}) do
    model
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate()
  end

  @doc """
  Updates an existing plan. `paddle_plan_id` is never changed, because
  subscriptions are linked to the plan by it.
  """
  def update_changeset(plan, attrs \\ %{}) do
    plan
    |> cast(attrs, List.delete(@required_fields ++ @optional_fields, :paddle_plan_id))
    |> validate()
  end

  @doc """
  Builds a plan whose Paddle Billing product and price are created after the
  plan is inserted, because the price description includes the plan ID. The IDs
  must be set with `billing_ids_changeset/3` in the same transaction.
  """
  def billing_draft_changeset(model, attrs \\ %{}) do
    model
    |> cast(attrs, @required_fields ++ [:paddle_plan_id])
    |> validate_limits()
  end

  @doc """
  Sets the plan's Paddle Billing product and price.
  """
  def billing_ids_changeset(plan, product_id, price_id) do
    plan
    |> change(billing_product_id: product_id, billing_price_id: price_id)
    |> validate()
  end

  @doc """
  Returns the ID that the checkout and the plan change use for the plan.
  A plan created in Paddle Billing has no Paddle Classic plan ID.
  """
  def checkout_plan_id(%__MODULE__{paddle_plan_id: nil, billing_product_id: product_id}),
    do: product_id

  def checkout_plan_id(%__MODULE__{paddle_plan_id: plan_id}), do: plan_id

  @doc """
  Marks the plan as manually subscribed to, see
  `Plausible.Billing.create_manual_subscription/2`.
  """
  def manual_subscription_changeset(plan) do
    plan
    |> change(paddle_plan_id: Plausible.Billing.Subscription.manual_plan_id())
    |> unique_paddle_plan_id_constraint()
  end

  defp validate(changeset) do
    changeset
    |> validate_limits()
    |> validate_either_id_required()
    |> unique_constraint([:team_id, :billing_product_id], error_key: :billing_product_id)
  end

  defp validate_limits(changeset) do
    changeset
    |> validate_number(:monthly_pageview_limit, less_than: @max)
    |> validate_number(:site_limit, less_than: @max)
    |> validate_number(:hourly_api_request_limit, less_than: @max)
    |> validate_required(@required_fields)
    |> unique_paddle_plan_id_constraint()
  end

  defp validate_either_id_required(changeset) do
    paddle_plan_id = get_field(changeset, :paddle_plan_id)
    billing_product_id = get_field(changeset, :billing_product_id)
    billing_price_id = get_field(changeset, :billing_price_id)

    cond do
      is_nil(paddle_plan_id) and is_nil(billing_product_id) ->
        changeset
        |> add_error(:billing_product_id, "must be set")
        |> add_error(:paddle_plan_id, "must be set unless Billing Product ID is set")

      not is_nil(billing_product_id) and is_nil(billing_price_id) ->
        add_error(changeset, :billing_price_id, "must be set together with Billing Product ID")

      is_nil(billing_product_id) and not is_nil(billing_price_id) ->
        add_error(changeset, :billing_product_id, "must be set together with Billing Price ID")

      true ->
        changeset
    end
  end

  defp unique_paddle_plan_id_constraint(changeset) do
    unique_constraint(changeset, [:team_id, :paddle_plan_id], error_key: :paddle_plan_id)
  end
end
