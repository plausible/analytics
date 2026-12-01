defmodule Plausible.Stats.FunnelQuery do
  @moduledoc """
  A query that evaluates a saved funnel.
  """

  defstruct site_id: nil,
            funnel: nil,
            input_date_range: nil,
            utc_time_range: nil,
            filters: [],
            timezone: nil,
            now: nil,
            site_native_stats_start_at: nil,
            debug_metadata: %{}
end
