defmodule Plausible.IngestRepo do
  @moduledoc """
  Write-centric access to analytics data, backed by Postgres.

  Also owns the analytics migrations in `priv/ingest_repo/migrations`, tracked
  in their own `ingest_schema_migrations` table. See `Plausible.AnalyticsRepo`.
  """

  use Plausible.AnalyticsRepo

  defmacro __using__(_) do
    quote do
      alias Plausible.IngestRepo
      import Ecto
      import Ecto.Query, only: [from: 1, from: 2]
    end
  end

  @impl true
  def prepare_query(_operation, query, opts) do
    {query, Keyword.delete(opts, :settings)}
  end

  # A single Postgres node never has replicas of its own tables.
  def clustered_table?(_table), do: false

  def replica_count(_table), do: 1
end
