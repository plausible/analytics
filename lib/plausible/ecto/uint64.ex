defmodule Plausible.Ecto.UInt64 do
  @moduledoc """
  Unsigned 64-bit integer stored in a signed Postgres `bigint`.

  ClickHouse has a native `UInt64`; Postgres does not. Values at or above
  2^63 (user and session ids are 64-bit hashes / random numbers) are stored
  wrapped around into the negative range, which keeps them unique, compact
  and indexable. They are unwrapped again when loaded.
  """
  use Ecto.Type

  import Bitwise

  @two_63 1 <<< 63
  @two_64 1 <<< 64

  @impl true
  def type, do: :bigint

  @impl true
  def cast(value) when is_integer(value) and value >= -@two_63 and value < @two_64,
    do: {:ok, value}

  def cast(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> cast(int)
      _ -> :error
    end
  end

  def cast(_), do: :error

  @impl true
  def dump(value) when is_integer(value), do: {:ok, to_signed(value)}
  def dump(nil), do: {:ok, nil}
  def dump(_), do: :error

  @impl true
  def load(value) when is_integer(value), do: {:ok, to_unsigned(value)}
  def load(nil), do: {:ok, nil}

  @doc "Maps an unsigned 64-bit value to the signed value stored in Postgres."
  def to_signed(value) when is_integer(value) and value >= @two_63, do: value - @two_64
  def to_signed(value) when is_integer(value), do: value

  @doc "Maps a stored signed value back to the unsigned 64-bit value."
  def to_unsigned(value) when is_integer(value) and value < 0, do: value + @two_64
  def to_unsigned(value) when is_integer(value), do: value
end
