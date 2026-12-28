defmodule Plausible.Repo.Migrations.AddCollectionModeToBillingSubscriptions do
  use Ecto.Migration

  def change do
    base_url = System.get_env("BASE_URL")

    cancel_url = Path.join(base_url, "/billing/portal/cancel_subscription")

    update_url =
      Path.join(base_url, "/billing/portal/update_subscription_payment_method")

    alter table(:billing_subscriptions) do
      add :collection_mode, :string, null: false, default: "automatic"
    end

    # drop only executed when going up
    execute "DROP VIEW all_subscriptions", "SELECT 1"

    # up and down versions of the view
    execute """
            CREATE VIEW all_subscriptions AS
            SELECT 
              COALESCE(cs.type, bs.type) AS type,
              COALESCE(cs.id, bs.id) AS id,
              cs.paddle_subscription_id,
              cs.paddle_plan_id,
              CASE WHEN cs.id IS NOT NULL THEN cs.update_url ELSE CONCAT('#{update_url}', '?__team=', t.identifier) END AS update_url,
              CASE WHEN cs.id IS NOT NULL THEN cs.cancel_url ELSE CONCAT('#{cancel_url}', '?__team=', t.identifier) END AS cancel_url,
              bs.billing_subscription_id,
              bs.billing_customer_id,
              bs.billing_product_id,
              bs.billing_price_id,
              COALESCE(cs.next_bill_amount, bs.next_bill_amount) AS next_bill_amount,
              COALESCE(cs.next_bill_date, bs.next_bill_date) AS next_bill_date,
              COALESCE(cs.last_bill_date, bs.last_bill_date) AS last_bill_date,
              COALESCE(cs.currency_code, bs.currency_code) AS currency_code,
              COALESCE(cs.status, bs.status) AS status,
              t.id AS team_id,
              COALESCE(cs.inserted_at, bs.inserted_at) AS inserted_at,
              COALESCE(cs.updated_at, bs.updated_at) AS updated_at,
              bs.billing_interval,
              bs.legacy_paddle_subscription_id,
              CASE
                WHEN cs.id IS NOT NULL AND cs.paddle_plan_id = 'manual-subscription' THEN 'manual'
                WHEN cs.id IS NOT NULL THEN 'automatic'
                ELSE bs.collection_mode
              END AS collection_mode
            FROM teams t
            LEFT JOIN LATERAL (
              SELECT 
                'classic' AS type,
                ss.id,
                ss.paddle_subscription_id,
                ss.paddle_plan_id,
                ss.update_url,
                ss.cancel_url,
                ss.next_bill_amount,
                ss.next_bill_date,
                ss.last_bill_date,
                ss.currency_code,
                ss.status,
                ss.updated_at,
                ss.inserted_at
              FROM subscriptions ss
              WHERE ss.team_id = t.id
              ORDER BY ss.inserted_at DESC, ss.id DESC
              LIMIT 1
            ) AS cs ON t.billing_customer_id IS NULL
            LEFT JOIN LATERAL (
              SELECT
                'billing' AS type,
                bss.id,
                bss.billing_subscription_id,
                bss.billing_customer_id,
                bss.billing_product_id,
                bss.billing_price_id,
                bss.legacy_paddle_subscription_id,
                bss.next_bill_amount,
                bss.next_bill_date,
                bss.last_bill_date,
                bss.currency_code,
                bss.status,
                bss.updated_at,
                bss.inserted_at,
                bss.billing_interval,
                bss.collection_mode
              FROM billing_subscriptions bss
              WHERE bss.team_id = t.id AND t.billing_customer_id = bss.billing_customer_id
            ) AS bs ON t.billing_customer_id IS NOT NULL
            WHERE cs.id IS NOT NULL OR bs.id IS NOT NULL
            """,
            """
            CREATE VIEW all_subscriptions AS
            SELECT 
              COALESCE(cs.type, bs.type) AS type,
              COALESCE(cs.id, bs.id) AS id,
              cs.paddle_subscription_id,
              cs.paddle_plan_id,
              CASE WHEN cs.id IS NOT NULL THEN cs.update_url ELSE CONCAT('#{update_url}', '?__team=', t.identifier) END AS update_url,
              CASE WHEN cs.id IS NOT NULL THEN cs.cancel_url ELSE CONCAT('#{cancel_url}', '?__team=', t.identifier) END AS cancel_url,
              bs.billing_subscription_id,
              bs.billing_customer_id,
              bs.billing_product_id,
              bs.billing_price_id,
              COALESCE(cs.next_bill_amount, bs.next_bill_amount) AS next_bill_amount,
              COALESCE(cs.next_bill_date, bs.next_bill_date) AS next_bill_date,
              COALESCE(cs.last_bill_date, bs.last_bill_date) AS last_bill_date,
              COALESCE(cs.currency_code, bs.currency_code) AS currency_code,
              COALESCE(cs.status, bs.status) AS status,
              t.id AS team_id,
              COALESCE(cs.inserted_at, bs.inserted_at) AS inserted_at,
              COALESCE(cs.updated_at, bs.updated_at) AS updated_at,
              bs.billing_interval,
              bs.legacy_paddle_subscription_id
            FROM teams t
            LEFT JOIN LATERAL (
              SELECT 
                'classic' AS type,
                ss.id,
                ss.paddle_subscription_id,
                ss.paddle_plan_id,
                ss.update_url,
                ss.cancel_url,
                ss.next_bill_amount,
                ss.next_bill_date,
                ss.last_bill_date,
                ss.currency_code,
                ss.status,
                ss.updated_at,
                ss.inserted_at
              FROM subscriptions ss
              WHERE ss.team_id = t.id
              ORDER BY ss.inserted_at DESC, ss.id DESC
              LIMIT 1
            ) AS cs ON t.billing_customer_id IS NULL
            LEFT JOIN LATERAL (
              SELECT
                'billing' AS type,
                bss.id,
                bss.billing_subscription_id,
                bss.billing_customer_id,
                bss.billing_product_id,
                bss.billing_price_id,
                bss.legacy_paddle_subscription_id,
                bss.next_bill_amount,
                bss.next_bill_date,
                bss.last_bill_date,
                bss.currency_code,
                bss.status,
                bss.updated_at,
                bss.inserted_at,
                bss.billing_interval
              FROM billing_subscriptions bss
              WHERE bss.team_id = t.id AND t.billing_customer_id = bss.billing_customer_id
            ) AS bs ON t.billing_customer_id IS NOT NULL
            WHERE cs.id IS NOT NULL OR bs.id IS NOT NULL
            """

    # drop only executed when going down
    execute "SELECT 1", "DROP VIEW all_subscriptions"
  end
end
