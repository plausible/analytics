defmodule Plausible.Billing.PaddleBilling.ImportMappingTest do
  use Plausible.DataCase, async: true

  alias Plausible.Billing.PaddleBilling.ImportMapping

  @moduletag :skip_extra_billing_run
  @moduletag :tmp_dir

  @starter_monthly_plan_id "910413"

  @header ~s("status","currency_code","subscription_external_id","discount_external_id","discount_description","discount_code","discount_type","discount_amount","discount_description","price_billing_cycle_interval","price_unit_price_amount","price_product_external_id","subscription_custom_data_value_1")

  setup do
    {:ok, team} = Plausible.Teams.get_or_create(new_user())
    {:ok, team: team}
  end

  test "copies the export and adds the Billing product of each row", %{
    team: team,
    tmp_dir: tmp_dir
  } do
    insert(:subscription,
      team: team,
      paddle_subscription_id: "1001",
      paddle_plan_id: @starter_monthly_plan_id
    )

    lines = [
      @header,
      row("1001", @starter_monthly_plan_id, team: team.id)
    ]

    assert [header, mapped] = run(tmp_dir, lines)

    assert [input_header, input_row] = parse(lines)
    assert header == input_header ++ ["billing_product_id", "excluded_reason"]
    assert mapped == input_row ++ [starter_billing_product_id(), ""]
  end

  test "keeps values with line breaks, commas and quotes in one row", %{
    team: team,
    tmp_dir: tmp_dir
  } do
    insert(:subscription,
      team: team,
      paddle_subscription_id: "1001",
      paddle_plan_id: @starter_monthly_plan_id
    )

    description = ~s(Non profit,\n"open source")
    lines = [@header, row("1001", @starter_monthly_plan_id, description: description)]

    assert [_, mapped] = run(tmp_dir, lines)

    assert mapped == List.last(parse(lines)) ++ [starter_billing_product_id(), ""]
    assert Enum.at(mapped, 4) == description
  end

  test "maps an enterprise subscription to the product of the team's enterprise plan", %{
    team: team,
    tmp_dir: tmp_dir
  } do
    insert(:subscription, team: team, paddle_subscription_id: "1001", paddle_plan_id: "123456")

    insert(:enterprise_plan,
      team: team,
      paddle_plan_id: "123456",
      billing_product_id: "pro_enterprise"
    )

    assert [_, mapped] = run(tmp_dir, [@header, row("1001", "123456")])

    assert Enum.take(mapped, -2) == ["pro_enterprise", ""]
  end

  test "excludes subscriptions that are not active in our database anymore", %{
    team: team,
    tmp_dir: tmp_dir
  } do
    insert(:subscription,
      team: team,
      paddle_subscription_id: "1001",
      paddle_plan_id: @starter_monthly_plan_id,
      status: :deleted
    )

    {:ok, past_due_team} = Plausible.Teams.get_or_create(new_user())

    insert(:subscription,
      team: past_due_team,
      paddle_subscription_id: "1002",
      paddle_plan_id: @starter_monthly_plan_id,
      status: :past_due
    )

    assert [_, deleted, past_due] =
             run(tmp_dir, [
               @header,
               row("1001", @starter_monthly_plan_id),
               row("1002", @starter_monthly_plan_id)
             ])

    assert Enum.take(deleted, -2) == ["", "inactive"]
    assert Enum.take(past_due, -2) == [starter_billing_product_id(), ""]
  end

  test "excludes subscriptions we don't have or can't map to a Billing product", %{
    team: team,
    tmp_dir: tmp_dir
  } do
    insert(:subscription, team: team, paddle_subscription_id: "1001", paddle_plan_id: "123456")
    insert(:enterprise_plan, team: team, paddle_plan_id: "123456", billing_product_id: nil)

    assert [_, unmapped, unknown] =
             run(tmp_dir, [
               @header,
               row("1001", "123456"),
               row("9999", @starter_monthly_plan_id)
             ])

    assert Enum.take(unmapped, -2) == ["", "no_billing_product"]
    assert Enum.take(unknown, -2) == ["", "not_found"]
  end

  test "summarises the export in the audit", %{team: team, tmp_dir: tmp_dir} do
    insert(:subscription,
      team: team,
      paddle_subscription_id: "1001",
      paddle_plan_id: @starter_monthly_plan_id
    )

    run(tmp_dir, [
      @header,
      row("1001", @starter_monthly_plan_id, team: team.id + 1, amount: "700", discount: "100"),
      row("9999", @starter_monthly_plan_id)
    ])

    audit = File.read!(Path.join(tmp_dir, "out/audit.md"))

    assert audit =~ "| Rows in the export | 2 |"
    assert audit =~ "| To migrate | 1 |"
    assert audit =~ "| Excluded: not_found | 1 |"
    assert audit =~ "| #{@starter_monthly_plan_id} | starter | 5 | month | 1 |"
    assert audit =~ "| USD | month | 7.00 | 1 |"
    assert audit =~ "| 1001 | #{@starter_monthly_plan_id} | 9 | 7.00 USD |"
    assert audit =~ "| 1001 | percentage | 100 | code | non profit | 100% off |"
    assert audit =~ "The passthrough has team #{team.id + 1}, our database has team #{team.id}"
    assert audit =~ "| 1001 | 100% discount |"
  end

  defp run(tmp_dir, lines) do
    input = Path.join(tmp_dir, "export.csv")
    File.write!(input, Enum.join(lines, "\n") <> "\n")

    :ok = ImportMapping.run(input, Path.join(tmp_dir, "out"))

    tmp_dir
    |> Path.join("out/mapped.csv")
    |> File.read!()
    |> NimbleCSV.RFC4180.parse_string(skip_headers: false)
  end

  defp parse(lines) do
    lines
    |> Enum.join("\n")
    |> NimbleCSV.RFC4180.parse_string(skip_headers: false)
  end

  defp row(subscription_id, plan_id, opts \\ []) do
    passthrough =
      case opts[:team] do
        nil -> "1"
        team_id -> "ee:true;user:1;team:#{team_id}"
      end

    discount =
      case opts[:discount] do
        nil -> ~s("NULL",#{csv_value(opts[:description] || "NULL")},"NULL","NULL","NULL","NULL")
        amount -> ~s("1","non profit","code","percentage","#{amount}","#{amount}% off")
      end

    ~s("active","USD",#{subscription_id},#{discount},"month",#{opts[:amount] || "900"},#{plan_id},"#{passthrough}")
  end

  defp starter_billing_product_id do
    Plausible.Billing.Plans.find(@starter_monthly_plan_id).billing_product_id
  end

  defp csv_value(value), do: ~s("#{String.replace(value, ~s("), ~s(""))}")
end
