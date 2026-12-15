defmodule Plausible.IngestRepo.Migrations.NullEmptyProps do
  @moduledoc """
  Lets events and sessions without custom props store NULL instead of two
  empty arrays (saves ~10% of the row size for new rows). The `events_v2` and
  `sessions_v2` views read NULL back as `{}`, so queries see no difference.
  See `priv/ingest_repo/sql/0004_null_empty_props.sql`.
  """
  use Ecto.Migration

  def up do
    for statement <- Plausible.MigrationUtils.sql_statements("0004_null_empty_props.sql") do
      execute(statement)
    end
  end

  def down do
    # The views keep their COALESCE, which is harmless once the columns are
    # NOT NULL again.
    execute ~s|UPDATE events_v2_raw SET "meta.key" = '{}', "meta.value" = '{}' WHERE "meta.key" IS NULL OR "meta.value" IS NULL|

    execute ~s|UPDATE sessions_v2_raw SET "entry_meta.key" = '{}', "entry_meta.value" = '{}' WHERE "entry_meta.key" IS NULL OR "entry_meta.value" IS NULL|

    execute ~s|ALTER TABLE events_v2_raw ALTER COLUMN "meta.key" SET NOT NULL, ALTER COLUMN "meta.key" SET DEFAULT '{}', ALTER COLUMN "meta.value" SET NOT NULL, ALTER COLUMN "meta.value" SET DEFAULT '{}'|

    execute ~s|ALTER TABLE sessions_v2_raw ALTER COLUMN "entry_meta.key" SET NOT NULL, ALTER COLUMN "entry_meta.key" SET DEFAULT '{}', ALTER COLUMN "entry_meta.value" SET NOT NULL, ALTER COLUMN "entry_meta.value" SET DEFAULT '{}'|
  end
end
