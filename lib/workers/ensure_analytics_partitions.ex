defmodule Plausible.Workers.EnsureAnalyticsPartitions do
  @moduledoc """
  Keeps monthly partitions of `events_v2_raw` and `sessions_v2_raw` created
  a few months ahead (Postgres-only, replaces ClickHouse's automatic parts).

  Rows for months without a partition land in the default partition, so a
  missed run never loses data.
  """

  use Oban.Worker, queue: :analytics_partitions

  @months_ahead 3

  @impl Oban.Worker
  def perform(_job) do
    Plausible.IngestRepo.query!(
      "SELECT plausible_ensure_partitions((now() - interval '1 month')::date, $1)",
      [@months_ahead]
    )

    :ok
  end
end
