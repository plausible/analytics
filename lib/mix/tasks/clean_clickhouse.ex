defmodule Mix.Tasks.CleanClickhouse do
  @moduledoc """
  Empties the analytics tables (events, sessions, imported stats). Used after
  the test suite. Kept under its upstream name.
  """
  use Mix.Task

  alias Plausible.IngestRepo

  @tables ~w(events_v2_raw sessions_v2_raw ingest_counters imported_visitors imported_sources
             imported_pages imported_entry_pages imported_exit_pages imported_custom_events
             imported_locations_raw imported_devices imported_browsers imported_operating_systems)

  def run(_) do
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started(:postgrex)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    case IngestRepo.start_link(pool_size: 1) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end

    IngestRepo.query!("TRUNCATE #{Enum.join(@tables, ", ")}")
  end
end
