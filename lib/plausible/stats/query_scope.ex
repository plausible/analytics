defmodule Plausible.Stats.QueryScope do
  @moduledoc """
  The scope of data that a stats query reads: which sites, which time range,
  which filters and which sample rate. Every query type converts to this
  struct, so that the low-level stats code works with all of them.
  """

  defstruct site_ids: [],
            utc_time_range: nil,
            site_native_stats_start_at: nil,
            now: nil,
            filters: [],
            sample_rate: nil

  @type t :: %__MODULE__{}
end
