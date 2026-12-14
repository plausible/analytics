defmodule Plausible.IngestRepo.Migrations.DropLegacyForkTables do
  @moduledoc """
  Removes tables, functions and triggers left in the database by earlier,
  pre-CE versions of this fork. None of them are used by Plausible CE.
  Does nothing on a database that never ran those versions.
  """
  use Ecto.Migration

  @tables ~w(events_rust_backup sessions_rust_backup location_names
    acquisition_source_categories acquisition_paid_sources _sqlx_migrations)

  @functions ~w(pl_ensure_partitions pl_acquisition_channel pl_canonical_tz
    pl_sites_canonical_tz)

  def up do
    execute "DROP TRIGGER IF EXISTS sites_canonical_tz ON sites"

    for table <- @tables do
      execute "DROP TABLE IF EXISTS #{table} CASCADE"
    end

    execute """
    DO $$
    DECLARE f regprocedure;
    BEGIN
      FOR f IN SELECT p.oid::regprocedure FROM pg_proc p
               WHERE p.pronamespace = current_schema()::regnamespace
                 AND p.proname = ANY(ARRAY['#{Enum.join(@functions, "','")}'])
      LOOP
        EXECUTE format('DROP FUNCTION IF EXISTS %s CASCADE', f);
      END LOOP;
    END $$
    """

    execute "DELETE FROM ingest_schema_migrations WHERE version = 20251212000002"
  end

  def down, do: :ok
end
