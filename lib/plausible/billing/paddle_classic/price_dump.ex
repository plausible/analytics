defmodule Plausible.Billing.PaddleClassic.PriceDump do
  @moduledoc """
  A task module for fetching prices via API and generating a local 
  JSON plan -> price mapping for Paddle Classic live and sandbox
  environments as well as a JSON for determining which plans are
  multi-currency and which aren't.
  """

  alias Plausible.Billing

  @prices_file "plan_prices.json"
  @plan_files ~w(
    legacy_plans.json
    plans_v1.json
    plans_v2.json
    plans_v3.json
    plans_v4.json
    plans_v5.json)
  @currency_parity_file "classic_plan_currency_parity.json"

  @sandbox_prices_file "sandbox_plan_prices.json"
  @sandbox_plan_files ~w(
    sandbox_legacy_plans.json
    sandbox_plans_v1.json
    sandbox_plans_v2.json
    sandbox_plans_v3.json
    sandbox_plans_v4.json
    sandbox_plans_v5.json
  )
  @sandbox_currency_parity_file "sandbox_classic_plan_currency_parity.json"

  @spec dump(:live | :sandbox, :stdio | :files) :: :ok
  def dump(target, output \\ :stdio) do
    {prices_file, plan_files, currency_parity_file} =
      if target == :live do
        {@prices_file, @plan_files, @currency_parity_file}
      else
        {@sandbox_prices_file, @sandbox_plan_files, @sandbox_currency_parity_file}
      end

    product_ids = all_product_ids(plan_files)

    with :ok <- dump_prices(product_ids, prices_file, output) do
      dump_currency_parity(currency_parity_file, output)
    end
  end

  defp dump_prices(product_ids, prices_file, output) do
    case Billing.PaddleClassic.api().fetch_prices(product_ids, "1.1.1.1") do
      {:ok, products} ->
        prices_json =
          products
          |> Enum.to_list()
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map(fn {plan_id, price} ->
            price_int = price |> Money.to_decimal() |> Decimal.to_integer()

            {plan_id, price_int}
          end)
          |> Jason.OrderedObject.new()
          |> Jason.encode!(pretty: true)

        if output == :files do
          File.write!(priv_path(prices_file), prices_json)
        else
          IO.puts("")
          IO.puts("-- #{prices_file} --")
          IO.puts("")
          IO.puts(prices_json)
        end

        :ok

      error ->
        error
    end
  end

  defp dump_currency_parity(currency_parity_file, output) do
    {:ok, plans} = Plausible.Billing.PaddleClassic.api().list_plans()

    {multi, single} = Enum.split_with(plans, &(map_size(&1["recurring_price"] || %{}) > 1))
    ids = fn plans -> plans |> Enum.map(&to_string(&1["id"])) |> Enum.sort() end

    currency_parity_json =
      [
        {"multi_currency_classic_paddle_plan_ids", ids.(multi)},
        {"single_currency_classic_paddle_plan_ids", ids.(single)}
      ]
      |> Jason.OrderedObject.new()
      |> Jason.encode!(pretty: true)

    if output == :files do
      File.write!(priv_path(currency_parity_file), currency_parity_json)
    else
      IO.puts("")
      IO.puts("-- #{currency_parity_file} --")
      IO.puts("")
      IO.puts(currency_parity_json)
    end

    :ok
  end

  @doc false
  def all_product_ids(plan_files) do
    Enum.flat_map(plan_files, fn file ->
      file
      |> priv_path()
      |> File.read!()
      |> Jason.decode!()
      |> Enum.flat_map(fn plan ->
        [plan["monthly_product_id"], plan["yearly_product_id"]]
        |> Enum.reject(&is_nil/1)
      end)
    end)
  end

  defp priv_path(file) do
    Application.app_dir(:plausible, ["priv", file])
  end
end
