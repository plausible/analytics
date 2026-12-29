defmodule Plausible.PendingStatsDeletions do
  @moduledoc """
  Context for pending stats deletions
  """

  import Ecto.Query

  alias Plausible.ClickhouseRepo
  alias Plausible.PendingStatsDeletion
  alias Plausible.Repo
  alias Plausible.Site

  @spec store(Site.t(), atom()) :: {:ok, PendingStatsDeletion.t()}
  def store(%Site{} = site, reason \\ :user_request) do
    Repo.insert(%PendingStatsDeletion{site_id: site.id, reason: reason})
  end

  @doc """
  All pending deletions
  """
  @spec list() :: [pos_integer()]
  def list() do
    from(p in PendingStatsDeletion, distinct: true, order_by: p.site_id, select: p.site_id)
    |> Repo.all()
  end

  # ClickHouse rejects query parameters larger than 128kb,
  # and the URL-encoded list of site ids must fit in one.
  @batch_size 10_000

  @spec batch_size() :: pos_integer()
  def batch_size(), do: @batch_size

  @doc """
  Pending deletions to process in a single run
  """
  @spec batch(pos_integer()) :: [pos_integer()]
  def batch(size \\ @batch_size) do
    from(p in PendingStatsDeletion,
      distinct: true,
      order_by: p.site_id,
      limit: ^size,
      select: p.site_id
    )
    |> Repo.all()
  end

  @doc """
  Clears pending deletion records for the given site_ids
  """
  @spec clear([pos_integer()]) :: {non_neg_integer(), nil}
  def clear([]), do: {0, nil}

  def clear(site_ids) do
    Repo.delete_all(from(p in PendingStatsDeletion, where: p.site_id in ^site_ids))
  end

  @all_stats_tables [
    "events_v2",
    "sessions_v2",
    "imported_browsers",
    "imported_devices",
    "imported_entry_pages",
    "imported_exit_pages",
    "imported_locations",
    "imported_operating_systems",
    "imported_pages",
    "imported_custom_events",
    "imported_sources",
    "imported_visitors"
  ]

  defp orphaned_clickhouse_site_ids() do
    pg_site_ids =
      from(s in Site.regular(), select: s.id)
      |> Repo.all()
      |> MapSet.new()

    {:ok, ch} =
      Ch.start_link(ClickhouseRepo.get_config_without_ch_query_execution_timeout())

    query =
      Enum.map_join(
        @all_stats_tables,
        "\nUNION DISTINCT\n",
        &"SELECT site_id FROM #{&1} GROUP BY site_id"
      )

    %Ch.Result{columns: ["site_id"], rows: rows} =
      DBConnection.run(
        ch,
        fn conn -> Ch.query!(conn, query, [], timeout: :infinity) end,
        timeout: :infinity
      )

    ch_site_ids = rows |> MapSet.new(fn [site_id] -> site_id end)

    MapSet.difference(ch_site_ids, pg_site_ids) |> MapSet.to_list()
  end
end
