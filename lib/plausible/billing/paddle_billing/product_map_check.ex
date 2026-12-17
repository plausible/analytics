defmodule Plausible.Billing.PaddleBilling.ProductMapCheck do
  @moduledoc """
  Checks the product map from Paddle against our plans.

  Paddle prepares the map. Each row has a Classic plan, its billing cycle and
  the Billing product chosen for it. `run/2` writes a report of the
  discrepancies:

    * `unknown_plan` - the Classic plan is not in the plan files or in the
      enterprise plans.
    * `no_billing_product` - our plan has no Billing product.
    * `product_mismatch` - our plan has a different Billing product.
    * `interval_mismatch` - our plan has a different billing cycle.
    * `missing_from_map` - a Classic plan of our active, past due or paused
      subscriptions is not in the map.

  Run it on the server:

      bin/plausible rpc 'Plausible.Billing.PaddleBilling.ProductMapCheck.run("/tmp/product_map.csv", "/tmp/product_map_report.md")'
  """

  use Plausible.Repo

  alias Plausible.Billing.{EnterprisePlan, PaddleClassic, Plan, Plans}
  alias Plausible.Billing.Subscription.Status

  require Status

  @report_header [
    "Classic plan ID",
    "Name",
    "Billing cycle",
    "Billing product in the map",
    "Reason",
    "Details"
  ]

  @spec run(Path.t(), Path.t()) :: :ok
  def run(input_path, output_path) do
    rows = read_rows(input_path)
    plan_ids = Enum.map(rows, & &1["classic_product_id"])

    enterprise_plans =
      enterprise_plans_by_plan_id(plan_ids)

    discrepancies =
      Enum.flat_map(rows, &check_row(&1, enterprise_plans)) ++
        plans_missing_from_map(plan_ids)

    File.write!(output_path, report(rows, discrepancies))
  end

  defp read_rows(path) do
    [header | rows] =
      path
      |> File.stream!()
      |> NimbleCSV.RFC4180.parse_stream(skip_headers: false)
      |> Enum.to_list()

    Enum.map(rows, fn values -> header |> Enum.zip(values) |> Map.new() end)
  end

  defp enterprise_plans_by_plan_id(plan_ids) do
    from(e in EnterprisePlan,
      where: e.paddle_plan_id in ^plan_ids,
      distinct: e.paddle_plan_id
    )
    |> Repo.all()
    |> Map.new(&{&1.paddle_plan_id, &1})
  end

  defp check_row(row, enterprise_plans) do
    case find_plan(row["classic_product_id"], enterprise_plans) do
      {:ok, plan} -> check_product(row, plan) ++ check_interval(row, plan)
      {:error, reason} -> [discrepancy(row, reason)]
    end
  end

  defp find_plan(plan_id, enterprise_plans) do
    case Plans.find(plan_id) || enterprise_plans[plan_id] do
      nil -> {:error, :unknown_plan}
      plan -> {:ok, plan}
    end
  end

  defp check_product(row, plan) do
    case {row["billing_product_id"], plan.billing_product_id} do
      {_, nil} ->
        [discrepancy(row, :no_billing_product)]

      {product_id, product_id} ->
        []

      {_, our_product_id} ->
        [discrepancy(row, :product_mismatch, "Our plan has #{our_product_id}")]
    end
  end

  defp check_interval(row, plan) do
    our_interval = plan_interval(plan, row["classic_product_id"])

    case map_interval(row["billing_cycle"]) do
      ^our_interval -> []
      _ -> [discrepancy(row, :interval_mismatch, "Our plan is #{our_interval}")]
    end
  end

  defp plan_interval(%Plan{monthly_product_id: plan_id}, plan_id), do: :monthly
  defp plan_interval(%Plan{yearly_product_id: plan_id}, plan_id), do: :yearly
  defp plan_interval(%EnterprisePlan{billing_interval: interval}, _plan_id), do: interval

  defp map_interval("month x 1"), do: :monthly
  defp map_interval("year x 1"), do: :yearly
  defp map_interval(_cycle), do: nil

  defp plans_missing_from_map(plan_ids) do
    from(s in PaddleClassic.Subscription,
      where: s.status in ^[Status.active(), Status.past_due(), Status.paused()],
      where: not is_nil(s.paddle_subscription_id),
      where: s.paddle_plan_id not in ^plan_ids,
      group_by: s.paddle_plan_id,
      order_by: s.paddle_plan_id,
      select: {s.paddle_plan_id, count(s.id)}
    )
    |> Repo.all()
    |> Enum.map(fn {plan_id, count} ->
      discrepancy(
        %{"classic_product_id" => plan_id},
        :missing_from_map,
        "#{count} subscriptions in our database"
      )
    end)
  end

  defp discrepancy(row, reason, details \\ nil) do
    [
      row["classic_product_id"],
      row["classic_product_name"],
      row["billing_cycle"],
      row["billing_product_id"],
      reason,
      details
    ]
  end

  defp report(rows, discrepancies) do
    [
      "# Paddle product map check\n\n",
      "Rows in the map: #{length(rows)}\n\n",
      "Discrepancies: #{length(discrepancies)}\n\n",
      report_table(discrepancies)
    ]
  end

  defp report_table([]), do: []

  defp report_table(discrepancies) do
    separator = Enum.map(@report_header, fn _ -> "---" end)
    Enum.map([@report_header, separator | discrepancies], &table_row/1)
  end

  defp table_row(cells) do
    ["| ", Enum.map_join(cells, " | ", &to_string/1), " |\n"]
  end
end
