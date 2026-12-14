defmodule Plausible.Workers.ClickhouseCleanSites do
  @moduledoc """
  Cleans analytics data (events, sessions, imported stats) of deleted sites
  asynchronously, in batches. Kept under its upstream name.
  """

  use Plausible.Repo
  use Plausible.ClickhouseRepo
  use Plausible.IngestRepo
  use Oban.Worker, queue: :clickhouse_clean_sites

  import Ecto.Query

  require Logger

  @tables_to_clear [
    "events_v2_raw",
    "sessions_v2_raw",
    "ingest_counters",
    "imported_browsers",
    "imported_devices",
    "imported_entry_pages",
    "imported_exit_pages",
    "imported_locations_raw",
    "imported_operating_systems",
    "imported_pages",
    "imported_custom_events",
    "imported_sources",
    "imported_visitors"
  ]

  def perform(_job) do
    deleted_sites = get_deleted_sites_with_clickhouse_data()

    if not Enum.empty?(deleted_sites) do
      Logger.notice(
        "Clearing analytics data for the following #{length(deleted_sites)} sites which have been deleted: #{inspect(deleted_sites)}"
      )

      for table <- @tables_to_clear do
        IngestRepo.query!(
          "DELETE FROM #{table} WHERE site_id = ANY($1)",
          [deleted_sites],
          timeout: :infinity
        )
      end
    end

    :ok
  end

  def get_deleted_sites_with_clickhouse_data() do
    pg_sites =
      from(s in Plausible.Site.regular(), select: s.id)
      |> Plausible.Repo.all()
      |> MapSet.new()

    # Loose index scan over (site_id, timestamp): one index probe per distinct
    # site instead of reading every event.
    %{rows: rows} =
      Plausible.ClickhouseRepo.query!(
        """
        WITH RECURSIVE site_ids AS (
          (SELECT site_id FROM events_v2_raw ORDER BY site_id LIMIT 1)
          UNION ALL
          SELECT (SELECT e.site_id FROM events_v2_raw e
                  WHERE e.site_id > site_ids.site_id ORDER BY e.site_id LIMIT 1)
          FROM site_ids WHERE site_ids.site_id IS NOT NULL
        )
        SELECT site_id FROM site_ids WHERE site_id IS NOT NULL
        """,
        [],
        timeout: :infinity
      )

    ch_sites = rows |> List.flatten() |> MapSet.new()

    MapSet.difference(ch_sites, pg_sites) |> MapSet.to_list()
  end
end
