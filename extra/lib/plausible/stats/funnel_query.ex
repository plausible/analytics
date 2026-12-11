defmodule Plausible.Stats.FunnelQuery do
  @moduledoc """
  A query that evaluates a saved funnel.
  """

  alias Plausible.Stats.QueryCore

  defstruct site_id: nil,
            funnel: nil,
            input_date_range: nil,
            utc_time_range: nil,
            comparison_utc_time_range: nil,
            filters: [],
            include: %Plausible.Stats.FunnelQuery.Include{},
            timezone: nil,
            now: nil,
            site_native_stats_start_at: nil,
            sample_rate: nil,
            revenue_available: false,
            debug_metadata: %{}

  def to_core(%__MODULE__{} = funnel_query) do
    %QueryCore{
      site_ids: [funnel_query.site_id],
      utc_time_range: funnel_query.utc_time_range,
      site_native_stats_start_at: funnel_query.site_native_stats_start_at,
      now: funnel_query.now,
      filters: funnel_query.filters,
      sample_rate: funnel_query.sample_rate,
      timezone: funnel_query.timezone,
      input_date_range: funnel_query.input_date_range
    }
  end
end
