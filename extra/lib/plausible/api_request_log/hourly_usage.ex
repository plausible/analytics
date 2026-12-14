defmodule Plausible.ApiRequestLog.HourlyUsage do
  @moduledoc """
  This GenServer reads each team's billable API request count for the current
  UTC hour from ClickHouse's `api_request_log` table. It stores the counts in
  ETS on each node so quota checks can read them locally.

  It polls every 10s by default, meaning there's a delay between writing API
  requests and counting. Combined with the write buffer flush interval, counts
  can lag by about 70s.
  """

  use GenServer

  require Logger

  alias Plausible.ApiRequestLog
  alias Plausible.Times

  @availability_key :available

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns the team's billable request count for the current UTC hour.

  Returns `:unavailable` until a poll succeeds for the current hour.
  If a poll fails, counts from the last successful poll remain valid for
  that hour.
  """
  @spec count(pos_integer(), DateTime.t()) :: non_neg_integer() | :unavailable
  def count(team_id, now) do
    hour = now |> Times.beginning_of_hour() |> DateTime.to_unix()

    if :ets.lookup(__MODULE__, @availability_key) == [{@availability_key, hour}] do
      case :ets.lookup(__MODULE__, team_id) do
        [{^team_id, ^hour, count}] -> count
        _ -> 0
      end
    else
      :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end

  @impl true
  def init(_opts) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {:ok, nil, {:continue, :poll}}
  end

  @impl true
  def handle_continue(:poll, nil), do: poll()

  @impl true
  def handle_info(:poll, nil), do: poll()

  defp poll do
    load_counts()
    schedule_next_poll()
    {:noreply, nil}
  end

  defp load_counts do
    now = DateTime.utc_now(:second)
    hour = now |> Times.beginning_of_hour() |> DateTime.to_unix()

    counts =
      now
      |> ApiRequestLog.billable_requests_this_hour_by_team()
      |> Enum.map(fn {team_id, count} -> {team_id, hour, count} end)

    :ets.insert(__MODULE__, [{@availability_key, hour} | counts])
    delete_stale_rows(hour)
  catch
    kind, reason ->
      Logger.warning(
        "Failed to load hourly API usage:\n\n  " <>
          Exception.format(kind, reason, __STACKTRACE__)
      )
  end

  defp delete_stale_rows(loaded_hour) do
    stored_hour = :"$1"
    team_count_pattern = {:_, stored_hour, :_}
    hour_differs = {:"=/=", stored_hour, loaded_hour}

    :ets.select_delete(__MODULE__, [{team_count_pattern, [hour_differs], [true]}])
  end

  defp schedule_next_poll do
    interval = Application.fetch_env!(:plausible, __MODULE__)[:interval]
    delay = interval - rem(System.os_time(:millisecond), interval)
    Process.send_after(self(), :poll, delay)
  end
end
