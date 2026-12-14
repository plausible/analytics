defmodule Plausible.AnalyticsRepo do
  @moduledoc """
  Shared setup for the repos that hold analytics data (events, sessions,
  imported stats).

  Upstream Plausible CE keeps that data in ClickHouse. This fork keeps it in
  the same Postgres database as everything else. The repos keep their CE
  names (`ClickhouseRepo`, `IngestRepo`, ...) so the rest of the code base
  stays close to upstream, but they are plain `Ecto.Adapters.Postgres` repos
  that reuse the connection settings of `Plausible.Repo`.

  They use their own connection pools and are never put in the SQL sandbox
  in tests: just like ClickHouse upstream, analytics rows are committed right
  away and tests isolate themselves by site id. This lets the ingestion write
  buffers (separate processes) write data that the test process can read.
  """

  # Keys of `Plausible.Repo`'s config that the analytics repos must not inherit.
  @not_inherited [:pool, :pool_size, :priv, :migration_source, :ownership_timeout]

  @doc false
  def inherit_config(repo_config) do
    base =
      :plausible
      |> Application.get_env(Plausible.Repo, [])
      |> Keyword.drop(@not_inherited)

    base
    |> Keyword.merge(repo_config)
    # sum()/avg() results decode as integers/floats, like ClickHouse's.
    |> Keyword.put(:types, Plausible.Postgres.AnalyticsTypes)
  end

  defmacro __using__(opts) do
    read_only = Keyword.get(opts, :read_only, false)

    quote do
      use Ecto.Repo,
        otp_app: :plausible,
        adapter: Ecto.Adapters.Postgres,
        read_only: unquote(read_only)

      @impl true
      def init(_type, config) do
        {:ok, Plausible.AnalyticsRepo.inherit_config(config)}
      end

      defoverridable init: 2
    end
  end
end
