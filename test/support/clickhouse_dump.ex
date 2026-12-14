defmodule Plausible.TestUtils.ClickhouseDump do
  @moduledoc """
  Loads `CSVWithNames` dumps taken from upstream ClickHouse tables (like the
  `fixture/markosaric_com_*_dump.csv` files) into the Postgres analytics tables.

  Upstream tests pipe these files straight into ClickHouse with
  `INSERT ... FORMAT CSVWithNames`. Postgres can't parse ClickHouse array
  literals or unsigned 64-bit ids, so the rows are converted here and
  written with COPY.
  """

  alias Plausible.Ingestion.Copy

  @uint64_columns ~w(user_id session_id)
  @array_columns ~w(meta.key meta.value entry_meta.key entry_meta.value)

  def load!(table, iodata) when table in ["events_v2", "sessions_v2"] do
    [header | rows] =
      iodata
      |> IO.iodata_to_binary()
      |> NimbleCSV.RFC4180.parse_string(skip_headers: false)

    columns = header

    rows =
      Enum.map(rows, fn row ->
        values =
          columns
          |> Enum.zip(row)
          |> Enum.map(fn {column, value} -> convert(column, value) end)

        values ++ [acquisition_channel(Enum.zip(columns, values))]
      end)

    {:ok, _} =
      Plausible.IngestRepo.transaction(
        fn ->
          Copy.copy!(
            Plausible.IngestRepo,
            table <> "_raw",
            columns ++ ["acquisition_channel"],
            Enum.map(rows, &Copy.encode_row/1)
          )
        end,
        timeout: :infinity
      )

    length(rows)
  end

  defp acquisition_channel(row) do
    row = Map.new(row)

    Plausible.Ingestion.AcquisitionChannel.get(
      row["referrer_source"],
      row["utm_medium"],
      row["utm_campaign"],
      row["utm_source"],
      row["click_id_param"] || ""
    )
  end

  defp convert(_column, "\\N"), do: nil

  defp convert(column, value) when column in @uint64_columns do
    {:ok, signed} = Plausible.Ecto.UInt64.dump(String.to_integer(value))
    signed
  end

  defp convert(column, value) when column in @array_columns, do: parse_array(value)

  defp convert("revenue_" <> _ = column, value) do
    if String.ends_with?(column, "_currency"), do: String.trim(value, " \0"), else: value
  end

  defp convert(_column, value), do: value

  # Parses ClickHouse array literals such as `['a','b\\'c']`.
  defp parse_array("[]"), do: []

  defp parse_array("[" <> rest) do
    rest |> String.trim_trailing("]") |> parse_items([])
  end

  defp parse_items("", acc), do: Enum.reverse(acc)
  defp parse_items("," <> rest, acc), do: parse_items(rest, acc)
  defp parse_items("'" <> rest, acc), do: parse_string(rest, "", acc)

  defp parse_string("\\" <> <<char::utf8, rest::binary>>, str, acc),
    do: parse_string(rest, str <> unescape(char), acc)

  defp parse_string("'" <> rest, str, acc), do: parse_items(rest, [str | acc])

  defp parse_string(<<char::utf8, rest::binary>>, str, acc),
    do: parse_string(rest, str <> <<char::utf8>>, acc)

  defp unescape(?n), do: "\n"
  defp unescape(?t), do: "\t"
  defp unescape(?r), do: "\r"
  defp unescape(?0), do: <<0>>
  defp unescape(char), do: <<char::utf8>>
end
