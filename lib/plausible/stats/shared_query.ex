defmodule Plausible.Stats.SharedQuery do
  @moduledoc """
  Runs read-only stats queries so that identical queries share one execution.

  A dashboard load fires a dozen requests at once, and each of them used to
  compute the same totals (e.g. total visitors for the percentage column)
  again. Here, the first caller of a query runs it; callers that ask for the
  same SQL and parameters while it runs wait for that result instead of
  running it again.

  Finished results are also kept for a short while (`:live_ttl`) or, when the
  query's time range lies entirely in the past and its data can no longer
  change, for longer (`:past_ttl`). Deleting or importing stats for a site
  drops that site's entries (`invalidate_site/1`). Both TTLs are 0 in tests,
  which leaves only the sharing of concurrent executions.

  Queries over more than a day can take seconds on Postgres when nothing is
  cached (e.g. a 12 month dashboard on a busy site). For those, an expired
  result is still served for `:stale_ttl` more milliseconds while one
  background run refreshes it ("stale while revalidate"), so only the very
  first load of such a dashboard waits for the database. Ranges of a day or
  less, and realtime, are always computed fresh after their TTL.
  """

  use GenServer

  require Logger

  alias Plausible.ClickhouseRepo

  @table __MODULE__
  @registry Plausible.Stats.SharedQuery.Registry
  @sweep_interval :timer.seconds(30)
  # results larger than this many rows are not kept after they are delivered
  @max_cached_rows 2_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker
    }
  end

  @doc """
  `ClickhouseRepo.all/2` for `ecto_query`, shared with identical concurrent
  calls and cached according to the time range of `stats_query` (a
  `Plausible.Stats.Query`, or `nil` for no caching).
  """
  def all(ecto_query, site_id, stats_query, repo_opts \\ []) do
    run(ecto_query, site_id, stats_query, fn -> ClickhouseRepo.all(ecto_query, repo_opts) end)
  end

  @doc "Like `all/4`, for `ClickhouseRepo.one/2`."
  def one(ecto_query, site_id, stats_query, repo_opts \\ []) do
    run(ecto_query, site_id, stats_query, fn -> ClickhouseRepo.one(ecto_query, repo_opts) end)
  end

  @doc "Drops every cached result of a site, e.g. after its stats were deleted or imported."
  def invalidate_site(site_id) do
    if :ets.whereis(@table) != :undefined do
      :ets.match_delete(@table, {{site_id, :_}, :done, :_, :_})
      # a refresh that is still running must not bring the old data back
      :ets.match_delete(@table, {{:refresh, {site_id, :_}}, :refreshing, :_, :_})
    end

    :ok
  end

  defp run(ecto_query, site_id, stats_query, fun) do
    if :ets.whereis(@table) == :undefined do
      fun.()
    else
      {sql, params} = Ecto.Adapters.SQL.to_sql(:all, ClickhouseRepo, ecto_query)
      key = {site_id, :crypto.hash(:sha256, :erlang.term_to_binary({sql, params}))}
      {ttl, stale_ttl} = ttl_ms(stats_query)
      fetch(key, ttl, fun, stale_ttl)
    end
  end

  @doc false
  # exposed for tests
  def fetch(key, ttl, fun, stale_ttl \\ 0) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, key) do
      [{^key, :done, result, {expires_at, _}}] when expires_at > now ->
        result

      [{^key, :done, result, {_, stale_until}}] when stale_until > now ->
        refresh_in_background(key, ttl, stale_ttl, fun)
        result

      [{^key, :running, pid, _}] when pid == self() ->
        fun.()

      [{^key, :running, pid, _}] ->
        await(key, pid, ttl, stale_ttl, fun)

      _ ->
        if :ets.insert_new(@table, {key, :running, self(), nil}) do
          execute(key, ttl, stale_ttl, fun)
        else
          # an expired result, or someone else just started it
          case :ets.lookup(@table, key) do
            [{^key, :running, pid, _}] when pid != self() ->
              await(key, pid, ttl, stale_ttl, fun)

            _ ->
              :ets.delete(@table, key)
              fetch(key, ttl, fun, stale_ttl)
          end
        end
    end
  end

  defp execute(key, ttl, stale_ttl, fun) do
    result =
      try do
        fun.()
      catch
        kind, reason ->
          # waiting callers fail the same way rather than running the
          # (e.g. timing out) query again each
          :ets.delete(@table, key)
          notify(key, {:error, kind, reason})
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    if ttl > 0 and small?(result) do
      :ets.insert(@table, done_entry(key, result, ttl, stale_ttl))
    else
      :ets.delete(@table, key)
    end

    notify(key, {:ok, result})
    result
  end

  defp done_entry(key, result, ttl, stale_ttl) do
    expires_at = System.monotonic_time(:millisecond) + ttl
    {key, :done, result, {expires_at, expires_at + stale_ttl}}
  end

  # One background run per key; the stale result stays in place meanwhile and
  # is replaced only by a successful run that was not invalidated.
  defp refresh_in_background(key, ttl, stale_ttl, fun) do
    marker = {:refresh, key}

    if :ets.insert_new(@table, {marker, :refreshing, nil, nil}) do
      Task.start(fn ->
        try do
          result = fun.()

          if small?(result) and :ets.take(@table, marker) != [] do
            :ets.insert(@table, done_entry(key, result, ttl, stale_ttl))
          end
        catch
          kind, reason ->
            Logger.warning(
              "Background refresh of a stats query failed: " <>
                Exception.format_banner(kind, reason)
            )
        after
          :ets.delete(@table, marker)
        end
      end)
    end

    :ok
  end

  defp await(key, pid, ttl, stale_ttl, fun) do
    {:ok, _} = Registry.register(@registry, key, nil)
    ref = Process.monitor(pid)

    # the result may have been published between the lookup and registering
    result =
      case :ets.lookup(@table, key) do
        [{^key, :running, ^pid, _}] ->
          receive do
            {__MODULE__, ^key, {:ok, result}} -> {:ok, result}
            {__MODULE__, ^key, {:error, kind, reason}} -> {:error, kind, reason}
            {:DOWN, ^ref, :process, ^pid, _} -> :retry
          end

        [{^key, :done, result, _}] ->
          {:ok, result}

        _ ->
          :retry
      end

    Process.demonitor(ref, [:flush])
    Registry.unregister(@registry, key)
    flush_messages(key)

    case result do
      {:ok, result} ->
        result

      {:error, kind, reason} ->
        :erlang.raise(kind, reason, [])

      :retry ->
        # the runner went away without a result (e.g. its request was
        # cancelled): run it ourselves, or join whoever started it again
        :ets.delete_object(@table, {key, :running, pid, nil})
        fetch(key, ttl, fun, stale_ttl)
    end
  end

  defp notify(key, message) do
    Registry.dispatch(@registry, key, fn entries ->
      for {pid, _} <- entries, do: send(pid, {__MODULE__, key, message})
    end)
  end

  defp flush_messages(key) do
    receive do
      {__MODULE__, ^key, _} -> flush_messages(key)
    after
      0 -> :ok
    end
  end

  defp small?(result) when is_list(result), do: length(result) <= @max_cached_rows
  defp small?(_), do: true

  defp ttl_ms(nil), do: {0, 0}

  defp ttl_ms(%Plausible.Stats.Query{} = query) do
    config = Application.get_env(:plausible, __MODULE__, [])
    live_ttl = Keyword.get(config, :live_ttl, 0)
    past_ttl = Keyword.get(config, :past_ttl, 0)
    stale_ttl = if longer_than_a_day?(query), do: Keyword.get(config, :stale_ttl, 0), else: 0

    cond do
      realtime?(query) -> {0, 0}
      past?(query) -> {past_ttl, if(past_ttl > 0, do: stale_ttl, else: 0)}
      live_ttl > 0 -> {live_ttl, stale_ttl}
      true -> {0, 0}
    end
  end

  defp longer_than_a_day?(%{utc_time_range: %{first: first, last: last}}) do
    DateTime.diff(last, first, :hour) > 25
  end

  defp longer_than_a_day?(_), do: false

  defp realtime?(query) do
    query.input_date_range in [:realtime, :realtime_30m]
  end

  # Events are stored with the time they arrived, so once the range ends a
  # little before now (allowing for the write buffers), its rows stop changing.
  defp past?(%{utc_time_range: %{last: last}, comparison_utc_time_range: comparison}) do
    settled = DateTime.add(DateTime.utc_now(), -120, :second)

    DateTime.compare(last, settled) == :lt and
      (is_nil(comparison) or DateTime.compare(comparison.last, settled) == :lt)
  end

  defp past?(_), do: false

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    Process.send_after(self(), :sweep, @sweep_interval)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = System.monotonic_time(:millisecond)
    :ets.select_delete(@table, [{{:_, :done, :_, {:_, :"$1"}}, [{:<, :"$1", now}], [true]}])
    Process.send_after(self(), :sweep, @sweep_interval)
    {:noreply, state}
  end
end
