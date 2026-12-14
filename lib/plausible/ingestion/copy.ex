defmodule Plausible.Ingestion.Copy do
  @moduledoc """
  Bulk writes to Postgres with `COPY ... FROM STDIN` (text format).

  COPY is the fastest way to load rows into Postgres: one round trip per batch,
  no per-row parameter binding and no statement size limits. This module
  encodes rows into COPY's text format and streams them through the given repo.
  """

  @doc """
  Copies `rows` (lists of already-encoded column values, see `encode_row/1`)
  into `table` (`columns` in the same order). Must run inside a transaction.
  """
  def copy!(repo, table, columns, encoded_rows, opts \\ []) do
    sql = "COPY #{table} (#{Enum.map_join(columns, ", ", &quote_name/1)}) FROM STDIN"
    stream = Ecto.Adapters.SQL.stream(repo, sql, [], opts)

    encoded_rows
    |> Stream.chunk_every(500)
    |> Stream.map(&IO.iodata_to_binary/1)
    |> Enum.into(stream)

    :ok
  end

  @doc "Quotes a column name the way Postgres expects (`meta.key` needs quoting)."
  def quote_name(name), do: [?", name |> to_string() |> String.replace("\"", "\"\""), ?"]

  @doc "Encodes one row (a list of values) as a line of COPY text format."
  def encode_row(values) do
    [Enum.map_intersperse(values, ?\t, &encode_value/1), ?\n]
  end

  @doc """
  Encodes a single value. `nil` becomes `\\N` (SQL NULL); callers that write
  NOT NULL columns replace `nil` with a default first.
  """
  def encode_value(nil), do: "\\N"
  def encode_value(true), do: "t"
  def encode_value(false), do: "f"
  def encode_value(value) when is_integer(value), do: Integer.to_string(value)
  def encode_value(value) when is_float(value), do: Float.to_string(value)
  def encode_value(%Decimal{} = value), do: Decimal.to_string(value, :normal)

  def encode_value(%NaiveDateTime{} = value),
    do: value |> NaiveDateTime.truncate(:second) |> NaiveDateTime.to_iso8601()

  def encode_value(%DateTime{} = value),
    do: value |> DateTime.to_naive() |> encode_value()

  def encode_value(%Date{} = value), do: Date.to_iso8601(value)

  def encode_value(value) when is_list(value) do
    value
    |> Enum.map_join(",", &array_element/1)
    |> then(&escape("{" <> &1 <> "}"))
  end

  def encode_value(value) when is_binary(value), do: escape(value)
  def encode_value(value) when is_atom(value), do: value |> Atom.to_string() |> escape()

  defp array_element(nil), do: "NULL"

  defp array_element(value) do
    value =
      value
      |> to_string()
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")

    "\"" <> value <> "\""
  end

  # COPY text format: backslash escapes for the delimiter, newlines and
  # backslash itself. Postgres text cannot hold NUL bytes, so they are dropped
  # (ClickHouse padded unknown FixedString values with them).
  defp escape(value) do
    if String.contains?(value, ["\\", "\t", "\n", "\r", <<0>>]) do
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("\t", "\\t")
      |> String.replace("\n", "\\n")
      |> String.replace("\r", "\\r")
      |> String.replace(<<0>>, "")
    else
      value
    end
  end
end
