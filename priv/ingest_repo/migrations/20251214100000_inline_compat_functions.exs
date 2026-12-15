defmodule Plausible.IngestRepo.Migrations.InlineCompatFunctions do
  @moduledoc """
  Redefines `to_timezone`, `from_timezone`, `multisearchany` and
  `multisearchanycaseinsensitive` so that Postgres inlines them into queries
  instead of calling them once per row (see
  `priv/ingest_repo/sql/0003_inlinable_functions.sql`). Same results, much
  faster time series and "contains" filters on large ranges.
  """
  use Ecto.Migration

  def up do
    for statement <- Plausible.MigrationUtils.sql_statements("0003_inlinable_functions.sql") do
      execute(statement)
    end
  end

  def down do
    # 0002 holds the previous definitions; all of its statements are idempotent
    for statement <- Plausible.MigrationUtils.sql_statements("0002_clickhouse_compat.sql") do
      execute(statement)
    end

    execute "DROP FUNCTION IF EXISTS plausible_substring_patterns(text[], boolean)"
  end
end
