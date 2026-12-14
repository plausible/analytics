defmodule Plausible.IngestRepo.Migrations.CreatePostgresAnalyticsSchema do
  @moduledoc """
  Creates the Postgres tables that replace upstream's ClickHouse analytics
  storage, plus SQL functions mirroring the ClickHouse functions that the
  stats queries use. The SQL lives in `priv/ingest_repo/sql/`.
  """
  use Ecto.Migration

  def up do
    for file <- ["0001_analytics_schema.sql", "0002_clickhouse_compat.sql"],
        statement <- Plausible.MigrationUtils.sql_statements(file) do
      execute(statement)
    end
  end

  def down do
    execute "DROP VIEW IF EXISTS events_v2"
    execute "DROP VIEW IF EXISTS sessions_v2"
    execute "DROP VIEW IF EXISTS imported_locations"

    for table <-
          ~w(events_v2_raw sessions_v2_raw imported_visitors imported_sources imported_pages
             imported_entry_pages imported_exit_pages imported_custom_events imported_locations_raw
             imported_devices imported_browsers imported_operating_systems ingest_counters
             location_data location_data_version) do
      execute "DROP TABLE IF EXISTS #{table}"
    end

    execute "DROP FUNCTION IF EXISTS plausible_ensure_partitions(date, integer)"
    execute "DROP FUNCTION IF EXISTS location_name(text, text)"
    execute "DROP FUNCTION IF EXISTS to_timezone(timestamp, text)"
    execute "DROP FUNCTION IF EXISTS from_timezone(timestamp, text)"
    execute "DROP FUNCTION IF EXISTS has(anycompatiblearray, anycompatible)"
    execute "DROP FUNCTION IF EXISTS empty(text)"
    execute "DROP FUNCTION IF EXISTS empty(anyarray)"
    execute "DROP FUNCTION IF EXISTS notempty(text)"
    execute "DROP FUNCTION IF EXISTS notempty(anyarray)"
    execute "DROP TABLE IF EXISTS timezone_aliases"
  end
end
