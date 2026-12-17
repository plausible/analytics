defmodule Plausible.Billing.PaddleBilling.ProductMapCheckTest do
  use Plausible.DataCase, async: true

  alias Plausible.Billing.PaddleBilling.ProductMapCheck
  alias Plausible.Billing.Plans

  @moduletag :skip_extra_billing_run
  @moduletag :tmp_dir

  @starter_monthly "910413"
  @starter_yearly "910414"

  test "reports no misfits for a map that matches our plans", %{tmp_dir: tmp_dir} do
    team = new_team()

    insert(:enterprise_plan,
      team: team,
      paddle_plan_id: "924240",
      billing_interval: :monthly,
      billing_product_id: "pro_enterprise"
    )

    insert(:enterprise_plan,
      team: new_team(),
      paddle_plan_id: "924240",
      billing_interval: :monthly,
      billing_product_id: "pro_enterprise"
    )

    insert(:subscription, team: team, paddle_subscription_id: "1", paddle_plan_id: "924240")

    report =
      run(tmp_dir, [
        [@starter_monthly, "Starter", "month x 1", starter_product()],
        [@starter_yearly, "Starter", "year x 1", starter_product()],
        ["924240", "Custom, 100k", "month x 1", "pro_enterprise"]
      ])

    assert report =~ "Rows in the map: 3"
    assert report =~ "Discrepancies: 0"
  end

  test "reports rows that don't match our plans", %{tmp_dir: tmp_dir} do
    team = new_team()

    insert(:enterprise_plan,
      team: team,
      paddle_plan_id: "924240",
      billing_interval: :yearly,
      billing_product_id: "pro_enterprise"
    )

    insert(:enterprise_plan, team: new_team(), paddle_plan_id: "925511", billing_product_id: nil)

    report =
      run(tmp_dir, [
        [@starter_monthly, "Starter", "month x 1", "pro_other"],
        [@starter_yearly, "Starter", "month x 1", starter_product()],
        ["924240", "Custom 100k", "month x 1", "pro_enterprise"],
        ["925511", "Custom 2M", "month x 1", "pro_unset"],
        ["999999", "Unknown", "month x 1", "pro_unknown"]
      ])

    assert report =~ "Discrepancies: 5"

    assert report =~
             "| #{@starter_monthly} | Starter | month x 1 | pro_other | product_mismatch | Our plan has #{starter_product()} |"

    assert report =~
             "| #{@starter_yearly} | Starter | month x 1 | #{starter_product()} | interval_mismatch | Our plan is yearly |"

    assert report =~
             "| 924240 | Custom 100k | month x 1 | pro_enterprise | interval_mismatch | Our plan is yearly |"

    assert report =~
             "| 925511 | Custom 2M | month x 1 | pro_unset | no_billing_product |  |"

    assert report =~ "| 999999 | Unknown | month x 1 | pro_unknown | unknown_plan |  |"
  end

  test "reports plans of our live subscriptions that are not in the map", %{tmp_dir: tmp_dir} do
    insert(:subscription, team: new_team(), paddle_subscription_id: "1", paddle_plan_id: "910415")

    insert(:subscription,
      team: new_team(),
      paddle_subscription_id: "2",
      paddle_plan_id: "910415",
      status: :past_due
    )

    insert(:subscription,
      team: new_team(),
      paddle_subscription_id: "3",
      paddle_plan_id: "910417",
      status: :deleted
    )

    insert(:free_subscription, team: new_team())

    report = run(tmp_dir, [[@starter_monthly, "Starter", "month x 1", starter_product()]])

    assert report =~ "Discrepancies: 1"
    assert report =~ "| 910415 |  |  |  | missing_from_map | 2 subscriptions in our database |"
  end

  defp run(tmp_dir, rows) do
    input = Path.join(tmp_dir, "product_map.csv")
    output = Path.join(tmp_dir, "report.md")

    File.write!(
      input,
      NimbleCSV.RFC4180.dump_to_iodata([
        ["classic_product_id", "classic_product_name", "billing_cycle", "billing_product_id"]
        | rows
      ])
    )

    :ok = ProductMapCheck.run(input, output)
    File.read!(output)
  end

  defp new_team do
    {:ok, team} = Plausible.Teams.get_or_create(new_user())
    team
  end

  defp starter_product, do: Plans.find(@starter_monthly).billing_product_id
end
