defmodule Plausible.Ingestion.WriteBuffer do
  @moduledoc """
  Buffers rows in memory and writes them to Postgres in batches.

  Upstream buffered RowBinary for ClickHouse; here the buffer holds rows that
  are already encoded for `COPY` (see `Plausible.Ingestion.Copy`) and hands
  them to the `:flush` function given at start-up, at most every
  `flush_interval_ms` or when `max_buffer_size` rows are waiting.
  """
  use GenServer
  require Logger

  alias Plausible.IngestRepo

  # When a flush fails (e.g. the database is restarting), rows are kept and
  # retried on the next tick, up to this many times the buffer limit.
  @max_retained_factor 10

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.fetch!(opts, :name))
  end

  def insert(server, rows) when is_list(rows) do
    GenServer.cast(server, {:insert, rows})
  end

  def flush(server) do
    GenServer.call(server, :flush, :infinity)
  end

  @impl true
  def init(opts) do
    buffer = opts[:buffer] || []
    max_buffer_size = opts[:max_buffer_size] || default_max_buffer_size()
    flush_interval_ms = opts[:flush_interval_ms] || default_flush_interval_ms()

    Process.flag(:trap_exit, true)
    timer = Process.send_after(self(), :tick, flush_interval_ms)

    {:ok,
     %{
       buffer: Enum.reverse(buffer),
       timer: timer,
       name: Keyword.fetch!(opts, :name),
       flush: Keyword.fetch!(opts, :flush),
       buffer_size: length(buffer),
       max_buffer_size: max_buffer_size,
       flush_interval_ms: flush_interval_ms
     }}
  end

  @impl true
  def handle_cast({:insert, rows}, state) do
    state = %{
      state
      | buffer: Enum.reverse(rows, state.buffer),
        buffer_size: state.buffer_size + length(rows)
    }

    if state.buffer_size >= state.max_buffer_size do
      Logger.notice("#{state.name} buffer full, flushing to Postgres")
      Process.cancel_timer(state.timer)
      state = do_flush(state)
      new_timer = Process.send_after(self(), :tick, state.flush_interval_ms)
      {:noreply, %{state | timer: new_timer}}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_info(:tick, state) do
    flushed? = state.buffer != []
    state = do_flush(state)
    timer = Process.send_after(self(), :tick, state.flush_interval_ms)

    # A flushed batch leaves a large heap behind; hibernating shrinks it to
    # what the (now empty) state needs until the next batch arrives.
    if flushed? and state.buffer == [] do
      {:noreply, %{state | timer: timer}, :hibernate}
    else
      {:noreply, %{state | timer: timer}}
    end
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl true
  def handle_call(:flush, _from, state) do
    %{timer: timer, flush_interval_ms: flush_interval_ms} = state
    Process.cancel_timer(timer)
    state = do_flush(state)
    new_timer = Process.send_after(self(), :tick, flush_interval_ms)
    {:reply, :ok, %{state | timer: new_timer}}
  end

  @impl true
  def terminate(_reason, %{name: name} = state) do
    Logger.notice("Flushing #{name} buffer before shutdown...")
    do_flush(state)
  end

  defp do_flush(%{buffer: []} = state), do: state

  defp do_flush(state) do
    %{buffer: buffer, buffer_size: buffer_size, name: name, flush: flush} = state
    rows = Enum.reverse(buffer)

    Logger.notice("Flushing #{buffer_size} row(s) from #{name}")

    try do
      flush.(rows)
      %{state | buffer: [], buffer_size: 0}
    rescue
      e ->
        if raise_on_flush_error?(), do: reraise(e, __STACKTRACE__)

        Logger.error(
          "Flushing #{name} failed: " <> Exception.format(:error, e, __STACKTRACE__)
        )

        if buffer_size > state.max_buffer_size * @max_retained_factor do
          Logger.error("Dropping #{buffer_size} row(s) from #{name}")
          %{state | buffer: [], buffer_size: 0}
        else
          state
        end
    end
  end

  defp raise_on_flush_error? do
    Keyword.get(Application.get_env(:plausible, IngestRepo), :raise_on_flush_error, false)
  end

  defp default_flush_interval_ms do
    Keyword.fetch!(Application.get_env(:plausible, IngestRepo), :flush_interval_ms)
  end

  defp default_max_buffer_size do
    Keyword.fetch!(Application.get_env(:plausible, IngestRepo), :max_buffer_size)
  end
end
