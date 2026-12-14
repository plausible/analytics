defmodule Plausible.DataMigration.LocationsSync do
  @moduledoc """
  Stores location names (countries, ISO 3166-2 subdivisions and GeoNames
  cities from the `Location` library) in the Postgres `location_data` table.

  `events_v2`, `sessions_v2` and `imported_locations` read names from it via
  the `location_name(type, id)` SQL function, the Postgres stand-in for
  upstream's ClickHouse dictionary.

  Only does work when `Location.version()` changed: run from a migration and
  from cron. Idempotent: the table is replaced in one transaction.
  """

  alias Plausible.IngestRepo

  @chunk_size 5_000

  def out_of_date?() do
    case IngestRepo.query("SELECT version FROM location_data_version", [], log: false) do
      {:ok, %{rows: [[stored_version]]}} -> stored_version != Location.version()
      _ -> true
    end
  end

  def run() do
    countries =
      Location.Country.all()
      |> Enum.map(fn %Location.Country{alpha_2: alpha_2, name: name} ->
        %{type: "country", id: alpha_2, name: name}
      end)

    subdivisions =
      Location.Subdivision.all()
      |> Enum.map(fn %Location.Subdivision{code: code, name: name} ->
        %{type: "subdivision", id: code, name: name}
      end)

    cities =
      Location.City.all()
      |> Enum.map(fn %Location.City{id: id, name: name} ->
        %{type: "city", id: Integer.to_string(id), name: name}
      end)

    rows =
      [countries, subdivisions, cities]
      |> Enum.concat()
      |> Enum.uniq_by(&{&1.type, &1.id})

    {:ok, _} =
      IngestRepo.transaction(
        fn ->
          IngestRepo.query!("TRUNCATE location_data")

          rows
          |> Enum.chunk_every(@chunk_size)
          |> Enum.each(&IngestRepo.insert_all("location_data", &1))

          IngestRepo.query!(
            """
            INSERT INTO location_data_version (singleton, version) VALUES (true, $1)
            ON CONFLICT (singleton) DO UPDATE SET version = EXCLUDED.version
            """,
            [Location.version()]
          )
        end,
        timeout: :infinity
      )

    :ok
  end
end
