defmodule Plausible.Repo.Migrations.AddBillingSubscriptionIdIndexToBillingSubscriptionEvents do
  use Ecto.Migration

  def change do
    create index(:billing_subscription_events, [:billing_subscription_id])
  end
end
