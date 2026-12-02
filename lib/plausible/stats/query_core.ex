defmodule Plausible.Stats.QueryCore do
  @moduledoc """
  The fields that every stats query type shares, for example the sites, the
  time range and the filters. Each query type converts itself with `to_core/1`,
  so that the low-level stats code works with all of them.
  """

  alias Plausible.Stats.DateTimeRange

  @enforce_keys [
    :site_ids,
    :utc_time_range,
    :site_native_stats_start_at,
    :now,
    :filters,
    :sample_rate,
    :timezone,
    :input_date_range
  ]

  defstruct @enforce_keys

  @type t :: %__MODULE__{}

  def date_range(%__MODULE__{} = query_core, options \\ []) do
    date_range = DateTimeRange.to_date_range(query_core.utc_time_range, query_core.timezone)

    if Keyword.get(options, :trim_trailing) do
      today = query_core.now |> DateTime.shift_zone!(query_core.timezone) |> DateTime.to_date()

      Date.range(
        date_range.first,
        clamp(today, date_range)
      )
    else
      date_range
    end
  end

  defp clamp(date, date_range) do
    cond do
      date in date_range -> date
      Date.before?(date, date_range.first) -> date_range.first
      Date.after?(date, date_range.last) -> date_range.last
    end
  end
end
