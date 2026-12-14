defmodule Plausible.LocationDB do
  @moduledoc """
  Loads the `location` library's lookup tables with less memory.

  `Location.load_all/0` builds two ETS tables of ~150k cities: by GeoNames id
  (used to name cities in the dashboard) and by name + country code (used only
  when importing from Google Analytics 4). The second one, ~25 MB, is built
  here on first use instead (`ensure_city_names/0`), by the process started
  with `child_spec/1`, which then owns it.
  """

  use GenServer

  @by_id Location.City
  @by_label Location.City.ByLabel

  @doc "Loads countries, subdivisions and cities by id. Call once at start-up."
  def load do
    Location.Country.load()
    Location.Subdivision.load()
    load_cities_by_id()
    :ok
  end

  @doc "Makes `Location.get_city/2` (by name and country code) available."
  def ensure_city_names do
    if :ets.whereis(@by_label) == :undefined do
      GenServer.call(__MODULE__, :ensure_city_names, :infinity)
    end

    :ok
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts), do: {:ok, nil}

  @impl true
  def handle_call(:ensure_city_names, _from, state) do
    if :ets.whereis(@by_label) == :undefined do
      table = :ets.new(@by_label, table_opts())

      :ets.foldl(
        fn {id, {name, country_code}}, :ok ->
          true = :ets.insert(table, {{name, country_code}, id})
          :ok
        end,
        :ok,
        @by_id
      )
    end

    {:reply, :ok, state}
  end

  # Same table, options and contents as `Location.City.load/0`, without the
  # by-label table.
  defp load_cities_by_id do
    table = :ets.new(@by_id, table_opts())

    source_file()
    |> File.stream!()
    |> Stream.chunk_every(15_000)
    |> Task.async_stream(
      fn chunk ->
        chunk
        |> LocationCSV.parse_stream()
        |> Stream.each(fn [id, name, country_code] ->
          true = :ets.insert(table, {String.to_integer(id), {name, String.trim(country_code)}})
        end)
        |> Stream.run()
      end,
      timeout: :infinity
    )
    |> Stream.run()
  end

  defp table_opts do
    [
      :set,
      :named_table,
      :public,
      :compressed,
      {:write_concurrency, true},
      {:read_concurrency, true},
      {:decentralized_counters, false}
    ]
  end

  defp source_file do
    Application.get_env(
      :location,
      :geonames_source_file,
      Application.app_dir(:location, "priv/geonames.lite.csv")
    )
  end
end
