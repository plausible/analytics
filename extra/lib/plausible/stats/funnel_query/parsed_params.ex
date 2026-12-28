defmodule Plausible.Stats.FunnelQuery.ParsedParams do
  @moduledoc """
  The parsed params that `FunnelQuery.Builder` builds a `%FunnelQuery{}` from.

  Set either `funnel_id` or `funnel`:

    * `funnel_id` - the id of a saved funnel. The builder loads it. The
      parsers set this field.
    * `funnel` - a `%Plausible.Funnel{}` that is not saved yet, for example
      the preview in the funnel settings. The builder uses it as it is and
      ignores `funnel_id`.
  """

  defstruct funnel_id: nil,
            funnel: nil,
            input_date_range: nil,
            relative_date: nil,
            filters: [],
            include: %Plausible.Stats.FunnelQuery.Include{},
            now: nil
end
