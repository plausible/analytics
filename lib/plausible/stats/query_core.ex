defmodule Plausible.Stats.QueryCore do
  @moduledoc """
  The fields that every stats query type shares, for example the sites, the
  time range and the filters. Each query type converts itself with `to_core/1`,
  so that the low-level stats code works with all of them.
  """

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
end
