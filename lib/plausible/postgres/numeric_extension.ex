defmodule Plausible.Postgres.NumericExtension do
  @moduledoc """
  Decodes Postgres `numeric` values as Elixir integers or floats.

  ClickHouse returns `sum(UInt64)` as an integer and `avg`/division results as
  floats, and the stats code relies on that. Postgres widens `sum(bigint)` and
  `avg(...)` to `numeric`, which Postgrex decodes as `Decimal`. The analytics
  repos (see `Plausible.AnalyticsRepo`) use this extension so query results
  keep ClickHouse's shape: numerics without a fractional part in their type
  (scale 0, e.g. `sum(bigint)`) become integers, the rest (e.g. `avg`,
  `round(x, 2)`) floats.

  Encoding is unchanged (Decimal, integer and float parameters all work).
  """
  import Postgrex.BinaryUtils, warn: false
  use Postgrex.BinaryExtension, send: "numeric_send"

  def encode(opts), do: Postgrex.Extensions.Numeric.encode(opts)

  def decode(_) do
    quote location: :keep do
      <<len::int32(), data::binary-size(len)>> ->
        data
        |> Postgrex.Extensions.Numeric.decode_numeric()
        |> unquote(__MODULE__).to_number()
    end
  end

  @doc false
  def to_number(%Decimal{coef: coef, exp: exp} = decimal) when is_integer(coef) do
    if exp >= 0 do
      Decimal.to_integer(decimal)
    else
      Decimal.to_float(decimal)
    end
  end

  # NaN / infinity
  def to_number(other), do: other
end

Postgrex.Types.define(
  Plausible.Postgres.AnalyticsTypes,
  [Plausible.Postgres.NumericExtension],
  json: Jason
)
