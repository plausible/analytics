defmodule Plausible.Imported.CSVImporter do
  @moduledoc """
  CSV importer from either S3 or local storage.

  Each CSV file is streamed into Postgres with `COPY ... FROM STDIN` into a
  temporary staging table, then moved into its `imported_*` table with the
  site and import ids. Like upstream's ClickHouse `input()`/`s3()` import,
  columns are matched by the names in the CSV header, unknown columns are
  ignored and rows outside the import's date range are skipped.
  """

  use Plausible.Imported.Importer
  import Ecto.Query, only: [from: 2]

  alias Plausible.IngestRepo

  @impl true
  def name(), do: :csv

  @impl true
  def label(), do: "CSV"

  @impl true
  def email_template(), do: "csv_import.html"

  @impl true
  def parse_args(%{"uploads" => uploads, "storage" => storage}) do
    uploads = Enum.reject(uploads, &String.starts_with?(&1["filename"], "imported_custom_props_"))

    [uploads: uploads, storage: storage]
  end

  @impl true
  def import_data(site_import, opts) do
    storage = Keyword.fetch!(opts, :storage)
    uploads = Keyword.fetch!(opts, :uploads)

    if storage == "local" do
      # we need to remove the imported files from local storage
      # after the importer has completed or ran out of attempts
      paths = Enum.map(uploads, &Map.fetch!(&1, "local_path"))

      Oban.insert!(
        Plausible.Workers.LocalImportAnalyticsCleaner.new(
          %{"import_id" => site_import.id, "paths" => paths},
          schedule_in: _one_hour = 3600
        )
      )
    end

    case storage do
      "s3" -> import_s3(site_import, uploads)
      "local" -> import_local(site_import, uploads)
    end
  rescue
    # we are cancelling on any argument or database errors, assuming they are permanent
    e in [ArgumentError, Postgrex.Error, NimbleCSV.ParseError] ->
      # see Plausible.Imported.Importer for more details on transient vs permanent errors
      {:error, Exception.message(e)}
  end

  def on_success(site_import, _extra_data) do
    has_scroll_depth? =
      Plausible.ClickhouseRepo.exists?(
        from(i in "imported_pages",
          where: i.site_id == ^site_import.site_id,
          where: i.import_id == ^site_import.id,
          where: i.total_scroll_depth_visits > 0,
          select: 1
        )
      )

    if has_scroll_depth? do
      site_import
      |> Ecto.Changeset.change(%{has_scroll_depth: true})
      |> Plausible.Repo.update!()
    end

    :ok
  end

  defp import_s3(site_import, uploads) do
    bucket = Plausible.S3.imports_bucket()

    Enum.each(uploads, fn upload ->
      %{"filename" => filename, "s3_url" => s3_url} = upload

      {table, _, _} = parse_filename!(filename)

      # s3_url is <endpoint>/<bucket>/<key>: the bucket always goes into the path
      [_bucket, key] =
        s3_url |> URI.parse() |> Map.fetch!(:path) |> String.trim_leading("/") |> String.split("/", parts: 2)

      chunks =
        bucket
        |> ExAws.S3.download_file(key, :memory, chunk_size: 512_000)
        |> ExAws.stream!()

      copy_csv!(site_import, table, chunks)
    end)
  end

  defp import_local(site_import, uploads) do
    Enum.each(uploads, fn upload ->
      %{"filename" => filename, "local_path" => local_path} = upload

      {table, _, _} = parse_filename!(filename)

      # we are reading in 512KB chunks for better performance
      # the default would've been line by line (not great for a CSV)
      copy_csv!(site_import, table, File.stream!(local_path, 512_000))
    end)
  end

  @staging "csv_import_staging"

  defp copy_csv!(site_import, table, chunks) do
    %{id: import_id, site_id: site_id, start_date: start_date, end_date: end_date} = site_import

    known = input_columns_with_types!(table)

    # Map the CSV header to staging columns: known columns by name, anything
    # else into throwaway text columns.
    staging_columns =
      chunks
      |> read_header()
      |> Enum.with_index()
      |> Enum.map(fn {name, index} ->
        case List.keyfind(known, name, 0) do
          {^name, type} -> {name, type}
          nil -> {"_ignored_#{index}", "text"}
        end
      end)
      |> Enum.uniq_by(fn {name, _type} -> name end)

    present = Enum.filter(known, fn {name, _} -> List.keymember?(staging_columns, name, 0) end)

    if not List.keymember?(present, "date", 0) do
      raise ArgumentError, "CSV file for #{table} has no date column"
    end

    text_columns = for {name, "text"} <- staging_columns, do: quote_name(name)

    columns_sql = Enum.map_join(staging_columns, ", ", fn {n, t} -> "#{quote_name(n)} #{t}" end)

    select_sql =
      Enum.map_join(present, ", ", fn
        {name, "text"} -> quote_name(name)
        {"date", _} -> ~s("date")
        {name, _type} -> "COALESCE(#{quote_name(name)}, 0)"
      end)

    target = if table == "imported_locations", do: "imported_locations_raw", else: table

    copy_options =
      if text_columns == [] do
        "FORMAT csv, HEADER true"
      else
        "FORMAT csv, HEADER true, FORCE_NOT_NULL (#{Enum.join(text_columns, ", ")})"
      end

    {:ok, _} =
      IngestRepo.transaction(
        fn ->
          IngestRepo.query!("CREATE TEMPORARY TABLE #{@staging} (#{columns_sql}) ON COMMIT DROP")

          stream =
            Ecto.Adapters.SQL.stream(
              IngestRepo,
              "COPY #{@staging} FROM STDIN WITH (#{copy_options})",
              []
            )

          Enum.into(chunks, stream)

          IngestRepo.query!(
            """
            INSERT INTO #{target} (site_id, import_id, #{Enum.map_join(present, ", ", &quote_name(elem(&1, 0)))})
            SELECT $1, $2, #{select_sql} FROM #{@staging}
            WHERE "date" >= $3 AND "date" <= $4
            """,
            [site_id, import_id, start_date, end_date],
            timeout: :infinity
          )
        end,
        timeout: :infinity
      )

    :ok
  end

  # Reads just enough of the stream to get the header line.
  defp read_header(chunks) do
    first_line =
      Enum.reduce_while(chunks, "", fn chunk, acc ->
        acc = acc <> chunk

        case :binary.split(acc, "\n") do
          [line, _rest] -> {:halt, line}
          [_no_newline_yet] -> {:cont, acc}
        end
      end)

    case NimbleCSV.RFC4180.parse_string(first_line, skip_headers: false) do
      [header] -> Enum.map(header, &String.trim/1)
      _ -> raise ArgumentError, "CSV file has no header"
    end
  end

  defp quote_name(name), do: ~s(") <> String.replace(name, ~s("), ~s("")) <> ~s(")

  input_structures = %{
    "imported_browsers" =>
      "date Date, browser String, browser_version String, visitors UInt64, visits UInt64, visit_duration UInt64, bounces UInt32, pageviews UInt64",
    "imported_devices" =>
      "date Date, device String, visitors UInt64, visits UInt64, visit_duration UInt64, bounces UInt32, pageviews UInt64",
    "imported_entry_pages" =>
      "date Date, entry_page String, visitors UInt64, entrances UInt64, visit_duration UInt64, bounces UInt32, pageviews UInt64",
    "imported_exit_pages" =>
      "date Date, exit_page String, visitors UInt64, visit_duration UInt64, exits UInt64, bounces UInt32, pageviews UInt64",
    "imported_custom_events" =>
      "date Date, name String, link_url String, path String, visitors UInt64, events UInt64",
    "imported_locations" =>
      "date Date, country String, region String, city UInt64, visitors UInt64, visits UInt64, visit_duration UInt64, bounces UInt32, pageviews UInt64",
    "imported_operating_systems" =>
      "date Date, operating_system String, operating_system_version String, visitors UInt64, visits UInt64, visit_duration UInt64, bounces UInt32, pageviews UInt64",
    "imported_pages" =>
      "date Date, hostname String, page String, visits UInt64, visitors UInt64, pageviews UInt64, total_scroll_depth UInt64, total_scroll_depth_visits UInt64, total_time_on_page UInt64, total_time_on_page_visits UInt64",
    "imported_sources" =>
      "date Date, source String, referrer String, utm_source String, utm_medium String, utm_campaign String, utm_content String, utm_term String, pageviews UInt64, visitors UInt64, visits UInt64, visit_duration UInt64, bounces UInt32",
    "imported_visitors" =>
      "date Date, visitors UInt64, pageviews UInt64, bounces UInt64, visits UInt64, visit_duration UInt64"
  }

  @doc """
  Extracts min/max date range from a list of uploads.

  Examples:

      iex> date_range([
      ...>   %{"filename" => "imported_devices_20190101_20210101.csv"},
      ...>   "pages_20200101_20220101.csv"
      ...> ])
      Date.range(~D[2019-01-01], ~D[2022-01-01])

      iex> date_range([])
      nil

  """
  @spec date_range([String.t() | %{String.t() => String.t()}, ...]) :: Date.Range.t() | nil
  def date_range([_ | _] = uploads), do: date_range(uploads, _start_date = nil, _end_date = nil)
  def date_range([]), do: nil

  defp date_range(
         [%{"filename" => "imported_custom_props_" <> _} | uploads],
         prev_start_date,
         prev_end_date
       ) do
    date_range(uploads, prev_start_date, prev_end_date)
  end

  defp date_range([upload | uploads], prev_start_date, prev_end_date) do
    filename =
      case upload do
        %{"filename" => filename} -> filename
        filename when is_binary(filename) -> filename
      end

    {_table, start_date, end_date} = parse_filename!(filename)

    start_date =
      if prev_start_date do
        Enum.min([start_date, prev_start_date], Date)
      else
        start_date
      end

    end_date =
      if prev_end_date do
        Enum.max([end_date, prev_end_date], Date)
      else
        end_date
      end

    date_range(uploads, start_date, end_date)
  end

  defp date_range([], first, last), do: Date.range(first, last)

  @spec parse_date!(String.t()) :: Date.t()
  defp parse_date!(<<yyyy::bytes-4, mm::bytes-2, dd::bytes-2>>) do
    Date.from_iso8601!("#{yyyy}-#{mm}-#{dd}")
  end

  @doc """
  Extracts table name and min/max dates from the filename.

  Examples:

      iex> parse_filename!("my_data.csv")
      ** (ArgumentError) invalid filename

      iex> parse_filename!("imported_devices_00010101_20250101.csv")
      {"imported_devices", ~D[0001-01-01], ~D[2025-01-01]}

      iex> parse_filename!("devices_00010101_20250101.csv")
      {"imported_devices", ~D[0001-01-01], ~D[2025-01-01]}

  """
  @spec parse_filename!(String.t()) ::
          {table :: String.t(), start_date :: Date.t(), end_date :: Date.t()}
  def parse_filename!(filename)

  pg_types = %{"Date" => "date", "String" => "text", "UInt64" => "bigint", "UInt32" => "bigint"}

  for {table, input_structure} <- input_structures do
    input_columns =
      input_structure
      |> String.split(",", trim: true)
      |> Enum.map(fn kv ->
        [col, type] = String.split(kv)
        {String.trim(col), Map.fetch!(pg_types, type)}
      end)

    defp input_columns_with_types!(unquote(table)), do: unquote(Macro.escape(input_columns))

    def parse_filename!(
          <<unquote(table)::bytes, ?_, start_date::8-bytes, ?_, end_date::8-bytes, ".csv">>
        ) do
      {unquote(table), parse_date!(start_date), parse_date!(end_date)}
    end

    "imported_" <> name = table

    def parse_filename!(
          <<unquote(name)::bytes, ?_, start_date::8-bytes, ?_, end_date::8-bytes, ".csv">>
        ) do
      {unquote(table), parse_date!(start_date), parse_date!(end_date)}
    end
  end

  def parse_filename!(_filename) do
    raise ArgumentError, "invalid filename"
  end

  @doc """
  Checks if the provided filename conforms to the expected format.

  Examples:

      iex> valid_filename?("my_data.csv")
      false

      iex> valid_filename?("imported_devices_00010101_20250101.csv")
      true

      iex> valid_filename?("devices_00010101_20250101.csv")
      true

  """
  @spec valid_filename?(String.t()) :: boolean
  def valid_filename?(filename) do
    try do
      parse_filename!(filename)
    else
      _ -> true
    rescue
      _ -> false
    end
  end

  @doc """
  Extracts the table name from the provided filename.

  Raises if the filename doesn't conform to the expected format.

  Examples:

      iex> extract_table("my_data.csv")
      ** (ArgumentError) invalid filename

      iex> extract_table("imported_devices_00010101_20250101.csv")
      "imported_devices"

      iex> extract_table("devices_00010101_20250101.csv")
      "imported_devices"

  """
  @spec extract_table(String.t()) :: String.t()
  def extract_table(filename) do
    {table, _start_date, _end_date} = parse_filename!(filename)
    table
  end

  @doc """
  Returns local directory for CSV imports storage.

  Builds upon `$DATA_DIR`, `$PERSISTENT_CACHE_DIR` or `$DEFAULT_DATA_DIR` (if set) and falls back to /tmp.

  `$DEFAULT_DATA_DIR` is set to `/var/lib/plausible` in container images.

  Examples:

      iex> local_dir = local_dir(_site_id = 37)
      iex> String.ends_with?(local_dir, "/plausible-imports/37")
      true

  """
  def local_dir(site_id) do
    data_dir = Application.get_env(:plausible, :data_dir)
    Path.join([data_dir || System.tmp_dir!(), "plausible-imports", Integer.to_string(site_id)])
  end
end
