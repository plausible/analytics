defmodule Plausible.Billing.PaddleBilling.ImportMapping do
  @moduledoc """
  Maps the Paddle Classic subscription export to Paddle Billing products.

  Paddle prepares the export. `run/2` writes two files to the output directory:

    * `mapped.csv` is a copy of the export, with the same columns and values,
      and two columns added at the end: `billing_product_id` and `excluded_reason`. A row with
      an `excluded_reason` is not meant to migrate.
    * `audit.md` is the aggregated summary that Paddle asks for.

  A row is excluded when:

    * `not_found` - we have no Classic subscription with its id.
    * `inactive` - our Classic subscription is not active, past due or paused
      anymore, so the export is stale.
    * `no_billing_product` - its Classic plan has no Billing product, in the
      plan files or in the team's enterprise plans.

  Run it on the server:

      bin/plausible rpc 'Plausible.Billing.PaddleBilling.ImportMapping.run("/tmp/export.csv", "/tmp/import")'
  """

  use Plausible.Repo

  alias Plausible.Billing.{EnterprisePlan, PaddleClassic, Plan, Plans, Subscriptions}
  alias Plausible.Billing.Subscription.Status

  prices_file = Application.app_dir(:plausible, ["priv", "plan_prices.json"])
  sandbox_prices_file = Application.app_dir(:plausible, ["priv", "sandbox_plan_prices.json"])

  @external_resource prices_file
  @external_resource sandbox_prices_file

  @plan_prices prices_file |> File.read!() |> JSON.decode!()
  @sandbox_plan_prices sandbox_prices_file |> File.read!() |> JSON.decode!()

  @added_columns ["billing_product_id", "excluded_reason"]

  @spec run(Path.t(), Path.t()) :: :ok
  def run(input_path, output_dir) do
    [header | value_rows] =
      input_path
      |> File.stream!()
      |> NimbleCSV.RFC4180.parse_stream(skip_headers: false)
      |> Enum.to_list()

    columns = column_indexes(header)

    rows =
      value_rows
      |> Enum.map(fn values ->
        %{
          raw: values,
          values: Map.new(columns, fn {name, i} -> {name, Enum.at(values, i)} end)
        }
      end)
      |> map_rows()

    File.mkdir_p!(output_dir)

    File.write!(
      Path.join(output_dir, "mapped.csv"),
      NimbleCSV.RFC4180.dump_to_iodata([
        header ++ @added_columns
        | Enum.map(rows, fn row -> row.raw ++ Enum.map(row.added, &(&1 || "")) end)
      ])
    )

    File.write!(Path.join(output_dir, "audit.md"), audit(rows))
  end

  @spec validate(Path.t(), Path.t(), Keyword.t()) :: :ok
  def validate(input_path, output_dir, opts \\ []) do
    [header | value_rows] =
      input_path
      |> File.stream!()
      |> NimbleCSV.RFC4180.parse_stream(skip_headers: false)
      |> Enum.to_list()

    rows = map_validation_rows(header, value_rows)

    File.mkdir_p!(output_dir)

    File.write!(Path.join(output_dir, "validation.md"), validate_rows(rows, opts))
  end

  defp column_indexes(header) do
    {columns, _seen} =
      header
      |> Enum.with_index()
      |> Enum.map_reduce(%{}, fn {name, i}, seen ->
        seen = Map.update(seen, name, 1, &(&1 + 1))
        name = if seen[name] == 1, do: name, else: "#{name}_#{seen[name]}"
        {{name, i}, seen}
      end)

    columns
  end

  defp map_validation_rows(header, rows) do
    Enum.map(rows, &Map.new(Enum.zip(header, &1)))
  end

  defp map_rows(rows) do
    subscriptions =
      rows
      |> Enum.map(&Map.fetch!(&1.values, "subscription_external_id"))
      |> Enum.uniq()
      |> then(&from(s in PaddleClassic.Subscription, where: s.paddle_subscription_id in ^&1))
      |> Repo.all()
      |> Map.new(&{&1.paddle_subscription_id, &1})

    team_ids = subscriptions |> Map.values() |> Enum.map(& &1.team_id)

    enterprise_plans =
      from(e in EnterprisePlan, where: e.team_id in ^team_ids)
      |> Repo.all()
      |> Map.new(&{{&1.team_id, &1.paddle_plan_id}, &1})

    Enum.map(rows, fn row ->
      subscription = subscriptions[row.values["subscription_external_id"]]
      plan = find_plan(subscription, row.values["price_product_external_id"], enterprise_plans)
      product_id = plan && plan.billing_product_id
      excluded_reason = excluded_reason(subscription, product_id)
      product_id = if excluded_reason, do: nil, else: product_id

      Map.merge(row, %{
        subscription: subscription,
        plan: plan,
        excluded_reason: excluded_reason,
        added: [product_id, excluded_reason]
      })
    end)
  end

  defp find_plan(nil, _plan_id, _enterprise_plans), do: nil

  defp find_plan(subscription, plan_id, enterprise_plans) do
    Plans.find(plan_id) || enterprise_plans[{subscription.team_id, plan_id}]
  end

  defp excluded_reason(nil, _product_id), do: "not_found"

  defp excluded_reason(subscription, product_id) do
    cond do
      not Subscriptions.resumable?(subscription) -> "inactive"
      is_nil(product_id) -> "no_billing_product"
      true -> nil
    end
  end

  defp validate_rows(rows, opts) do
    ignore_count? = Keyword.get(opts, :ignore_count?, false)

    subscriber_counts =
      if not ignore_count? do
        from(
          s in PaddleClassic.Subscription,
          where: s.status in [:active, :past_due, :paused],
          group_by: s.paddle_plan_id,
          select: {s.paddle_plan_id, count(s.id)}
        )
        |> Repo.all()
        |> Map.new()
      end

    enterprise_plans =
      from(e in EnterprisePlan)
      |> Repo.all()
      |> Enum.flat_map(fn e -> [{e.paddle_plan_id, e}, {e.billing_product_id, e}] end)
      |> Map.new()

    rows = Enum.map(rows, &validate_row(&1, enterprise_plans, subscriber_counts))
    invalid = Enum.reject(rows, & &1.valid?)

    [
      "# Paddle export confirmation validation\n\n",
      section("Summary", ["", "Count"], [
        ["Rows in the export", length(rows)],
        ["Valid", Enum.count(rows, & &1.valid?)],
        ["Invalid overall", length(invalid)]
        | Enum.map(
            count_by(
              rows,
              fn
                %{error: {error, _}} -> error
                %{error: error} -> error
              end,
              reject: nil
            ),
            fn [error, count] ->
              ["Invalid: #{inspect(error)}", count]
            end
          )
      ]),
      "\n\n",
      section(
        "Invalid entries",
        [
          "Classic plan name",
          "Classic plan ID",
          "Billing product ID",
          "Billing cycle",
          "Subscribers",
          "Error"
        ],
        invalid
        |> Enum.map(fn %{data: data, error: error} ->
          [
            data["classic_product_name"],
            data["classic_product_id"],
            data["billing_product_id"],
            data["billing_cycle"],
            data["subscribers"],
            inspect(error)
          ]
        end)
      )
    ]
  end

  defp validate_row(row, enterprise_plans, subscriber_counts) do
    classic_product_id = Map.fetch!(row, "classic_product_id")
    billing_cycle = Map.fetch!(row, "billing_cycle")
    billing_product_id = Map.fetch!(row, "billing_product_id")
    subscribers_count = String.to_integer(Map.fetch!(row, "subscribers"))

    error =
      with {:classic_plan, classic_plan} when is_map(classic_plan) <-
             {:classic_plan,
              Plans.find(classic_product_id) || enterprise_plans[classic_product_id]},
           {:billing_product, billing_product} when is_map(billing_product) <-
             {:billing_product,
              Plans.find_by_billing_product(billing_product_id) ||
                enterprise_plans[billing_product_id]},
           {:plans_match, :ok} <-
             {:plans_match,
              check_plans_match(billing_cycle, classic_product_id, classic_plan, billing_product)},
           {:subscribers_count, :ok} <-
             {:subscribers_count,
              check_subscribers_count(classic_product_id, subscribers_count, subscriber_counts)} do
        nil
      else
        {:classic_plan, nil} -> :no_classic_plan
        {:billing_product, nil} -> :no_billing_product
        {:plans_match, error} -> error
        {:subscribers_count, error} -> error
      end

    if error do
      %{data: row, valid?: false, error: error}
    else
      %{data: row, valid?: true, error: nil}
    end
  end

  defp check_plans_match(billing_cycle, classic_plan_id, classic_plan, billing_product) do
    with {:same_plan, true} <- {:same_plan, classic_plan == billing_product},
         {:billing_cycle, :ok} <-
           {:billing_cycle, check_billing_cycle(billing_cycle, classic_plan, classic_plan_id)} do
      :ok
    else
      {:same_plan, false} -> :different_plans
      {:billing_cycle, error} -> error
    end
  end

  defp check_billing_cycle("year x 1", %{yearly_product_id: classic_plan_id}, classic_plan_id) do
    :ok
  end

  defp check_billing_cycle("year x 1", %{billing_interval: :yearly}, _classic_plan_id) do
    :ok
  end

  defp check_billing_cycle("year x 1", %{monthly_product_id: classic_plan_id}, classic_plan_id) do
    :monthly_instead_of_yearly
  end

  defp check_billing_cycle("year x 1", %{billing_interval: :monthly}, _classic_plan_id) do
    :monthly_instead_of_yearly
  end

  defp check_billing_cycle("month x 1", %{monthly_product_id: classic_plan_id}, classic_plan_id) do
    :ok
  end

  defp check_billing_cycle("month x 1", %{billing_interval: :monthly}, _classic_plan_id) do
    :ok
  end

  defp check_billing_cycle("month x 1", %{yearly_product_id: classic_plan_id}, classic_plan_id) do
    :yearly_instead_of_monthly
  end

  defp check_billing_cycle("month x 1", %{billing_interval: :yearly}, _classic_plan_id) do
    :yearly_instead_of_monthly
  end

  defp check_billing_cycle(billing_cycle, _, _) do
    {:unknown_billing_cycle, billing_cycle}
  end

  defp check_subscribers_count(_plan_id, _reported_subscribers_count, nil), do: :ok

  defp check_subscribers_count(plan_id, reported_subscribers_count, subscriber_counts) do
    found_count = subscriber_counts[plan_id] || 0

    if reported_subscribers_count == found_count do
      :ok
    else
      {:different_subscribers_count, found_count}
    end
  end

  defp audit(rows) do
    included = Enum.reject(rows, & &1.excluded_reason)

    [
      "# Paddle Classic export audit\n\n",
      section("Summary", ["", "Count"], [
        ["Rows in the export", length(rows)],
        ["To migrate", length(included)]
        | Enum.map(count_by(rows, & &1.excluded_reason, reject: nil), fn [reason, count] ->
            ["Excluded: #{reason}", count]
          end)
      ]),
      section(
        "Status in our database",
        ["Status", "Count"],
        count_by(rows, &(&1.subscription && &1.subscription.status), nil: "not found")
      ),
      "All other sections count only the rows to migrate.\n\n",
      section(
        "Subscribers by plan",
        ["Classic plan ID", "Plan", "Generation", "Interval", "Count"],
        included
        |> Enum.filter(&match?(%Plan{}, &1.plan))
        |> Enum.frequencies_by(fn row ->
          {row.values["price_product_external_id"], row.plan.kind, row.plan.generation,
           row.values["price_billing_cycle_interval"]}
        end)
        |> Enum.sort_by(fn {_, count} -> -count end)
        |> Enum.map(fn {{plan_id, kind, generation, interval}, count} ->
          [plan_id, kind, generation, interval, count]
        end)
      ),
      section(
        "Enterprise subscribers",
        ["Interval", "Count"],
        included
        |> Enum.filter(&match?(%EnterprisePlan{}, &1.plan))
        |> count_by(& &1.values["price_billing_cycle_interval"])
      ),
      section(
        "Subscribers by currency and price",
        ["Currency", "Interval", "Price", "Count"],
        included
        |> Enum.frequencies_by(fn row ->
          {row.values["currency_code"], row.values["price_billing_cycle_interval"], price(row)}
        end)
        |> Enum.sort_by(fn {_, count} -> -count end)
        |> Enum.map(fn {{currency, interval, price}, count} ->
          [currency, interval, price, count]
        end)
      ),
      section(
        "Prices different from the catalogue",
        ["Subscription", "Classic plan ID", "Catalogue price (USD)", "Price"],
        included
        |> Enum.filter(&custom_price?/1)
        |> Enum.map(fn row ->
          [
            row.values["subscription_external_id"],
            row.values["price_product_external_id"],
            catalogue_price(row),
            "#{price(row)} #{row.values["currency_code"]}"
          ]
        end),
        "Only USD prices of plans from the plan files. Enterprise prices are custom."
      ),
      section(
        "Discounts",
        ["Subscription", "Type", "Amount", "Code", "Description", "Description 2"],
        included
        |> Enum.filter(&present?(&1.values["discount_external_id"]))
        |> Enum.map(fn row ->
          [
            row.values["subscription_external_id"],
            row.values["discount_type"],
            row.values["discount_amount"],
            row.values["discount_code"],
            row.values["discount_description"],
            row.values["discount_description_2"]
          ]
        end),
        "The export does not say whether a discount is recurring or one-time."
      ),
      section(
        "Unusual cases",
        ["Subscription", "Case"],
        Enum.flat_map(included, &unusual_cases/1) ++ shared_teams(included)
      )
    ]
  end

  defp section(title, header, rows, note \\ nil) do
    [
      "## #{title}\n\n",
      if(note, do: "#{note}\n\n", else: ""),
      if rows == [] do
        "None.\n\n"
      else
        [
          table_row(header),
          table_row(Enum.map(header, fn _ -> "---" end)),
          Enum.map(rows, &table_row/1),
          "\n"
        ]
      end
    ]
  end

  defp table_row(cells), do: ["| ", Enum.map_join(cells, " | ", &to_string/1), " |\n"]

  defp count_by(rows, fun, opts \\ []) do
    rows
    |> Enum.map(fun)
    |> Enum.reject(&(Keyword.has_key?(opts, :reject) and &1 == opts[:reject]))
    |> Enum.map(&(&1 || opts[nil]))
    |> Enum.frequencies()
    |> Enum.sort_by(fn {_, count} -> -count end)
    |> Enum.map(fn {value, count} -> [value, count] end)
  end

  defp price(row) do
    row.values["price_unit_price_amount"]
    |> String.to_integer()
    |> Decimal.new()
    |> Decimal.div(100)
    |> Decimal.round(2)
  end

  defp catalogue_price(row) do
    prices =
      if Application.get_env(:plausible, :environment) == "staging",
        do: @sandbox_plan_prices,
        else: @plan_prices

    prices[row.values["price_product_external_id"]]
  end

  defp custom_price?(row) do
    catalogue_price = catalogue_price(row)

    match?(%Plan{}, row.plan) and row.values["currency_code"] == "USD" and
      not is_nil(catalogue_price) and
      Decimal.compare(price(row), Decimal.new(catalogue_price)) != :eq
  end

  defp unusual_cases(row) do
    subscription = row.subscription
    id = row.values["subscription_external_id"]

    [
      passthrough_team_id(row) not in [nil, subscription.team_id] &&
        "The passthrough has team #{passthrough_team_id(row)}, our database has team #{subscription.team_id}",
      row.values["price_product_external_id"] != subscription.paddle_plan_id &&
        "The export has plan #{row.values["price_product_external_id"]}, our database has plan #{subscription.paddle_plan_id}",
      row.values["currency_code"] != subscription.currency_code &&
        "The export has currency #{row.values["currency_code"]}, our database has #{subscription.currency_code}",
      not Status.active?(subscription) &&
        "The status in our database is #{subscription.status}",
      row.values["discount_amount"] == "100" && "100% discount"
    ]
    |> Enum.filter(& &1)
    |> Enum.map(&[id, &1])
  end

  defp shared_teams(rows) do
    rows
    |> Enum.group_by(& &1.subscription.team_id)
    |> Enum.filter(fn {_, team_rows} -> length(team_rows) > 1 end)
    |> Enum.flat_map(fn {team_id, team_rows} ->
      Enum.map(team_rows, fn row ->
        [
          row.values["subscription_external_id"],
          "Team #{team_id} has #{length(team_rows)} subscriptions in the export"
        ]
      end)
    end)
  end

  defp passthrough_team_id(row) do
    case Regex.run(~r/(?:^|;)team:(\d+)/, row.values["subscription_custom_data_value_1"] || "") do
      [_, team_id] -> String.to_integer(team_id)
      nil -> nil
    end
  end

  defp present?(value), do: value not in [nil, "", "NULL"]
end
