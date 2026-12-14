defmodule Plausible.ClickhouseRepo do
  @moduledoc """
  Read-only access to analytics data (events, sessions, imported stats).

  Kept under its upstream name, but backed by Postgres. See `Plausible.AnalyticsRepo`.
  """
  use Plausible

  use Plausible.AnalyticsRepo, read_only: true

  defmacro __using__(_) do
    quote do
      alias Plausible.ClickhouseRepo
      import Ecto
      import Ecto.Query, only: [from: 1, from: 2]
    end
  end

  @task_timeout 60_000
  def parallel_tasks(queries, opts \\ []) do
    ctx = OpenTelemetry.Ctx.get_current()

    execute_with_tracing = fn fun ->
      OpenTelemetry.Ctx.attach(ctx)
      fun.()
    end

    max_concurrency = Keyword.get(opts, :max_concurrency, 3)

    task_timeout =
      on_ee do
        @task_timeout
      else
        # Quadruple the repo timeout to ensure the task doesn't timeout before db_connection does.
        # This maintains the default ratio (@task_timeout / default_timeout = 60_000 / 15_000 = 4).
        timeout = Keyword.get(config(), :timeout, 15_000)
        max(timeout * 4, @task_timeout)
      end

    Task.async_stream(queries, execute_with_tracing,
      max_concurrency: max_concurrency,
      timeout: task_timeout
    )
    |> Enum.to_list()
    |> Keyword.values()
  end

  @impl true
  def prepare_query(_operation, query, opts) do
    # Upstream attaches the Plausible query as a ClickHouse `log_comment`.
    # Postgres has no equivalent per-query setting, so just drop it.
    {_plausible_query, opts} = Keyword.pop(opts, :query)
    {query, Keyword.delete(opts, :settings)}
  end
end
