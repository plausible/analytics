defmodule Plausible.Stats.FunnelQuery.ParsedParams do
  @moduledoc false

  defstruct funnel_id: nil,
            input_date_range: nil,
            relative_date: nil,
            filters: [],
            include: %Plausible.Stats.FunnelQuery.Include{},
            now: nil
end
