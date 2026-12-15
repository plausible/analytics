defmodule Plausible.Stats.FunnelQuery.Result do
  @moduledoc """
  The result of a `%FunnelQuery{}`, built by `FunnelQuery.Runner`.

  `results` and `comparison_results` have the same shape:

    * `all_visitors` - all visitors in the time range that match filters.
      Includes visitors who did not enter the funnel (i.e. did not complete
      step 1).
    * `steps` - a list of ordered funnel steps. Each step is a map with:
      * `name` - the display name of the step.
      * `visitors` - the visitors that reached the step.
      * `conversion_rate` - the percentage of the first step's visitors, that
        reached this step. It is 100 for the first step, unless there are no
        entering visitors.
      * `conversion_rate_step` - the percentage of the previous stage visitors
        that reached this step.
      * `dropoff` - the number of visitors of the previous stage that did not
        reach this step.
      * `revenue`, `revenue_per_visitor` - only on a revenue step.

  While the "previous stage" mostly means the previous funnel step, there are
  two exceptions:

  * For the first step, the previous stage is `all_visitors`
  * For a flexible funnel's last step, the previous stage is the first funnel
    step, even if there are other steps between.
  """

  alias Plausible.Stats.{DateTimeRange, FunnelQuery}

  defstruct [:results, :comparison_results, :query]

  @type t :: %__MODULE__{}

  def from(%FunnelQuery.Runner{} = runner) do
    %__MODULE__{
      results: runner.main_results,
      comparison_results: runner.comparison_results,
      query: query(runner) |> Jason.OrderedObject.new()
    }
  end

  defp query(%FunnelQuery.Runner{site: site, main_query: funnel_query}) do
    comparison_date_range_kw =
      if funnel_query.include.compare do
        [
          comparison_date_range:
            date_range(funnel_query.comparison_utc_time_range, funnel_query.timezone)
        ]
      else
        []
      end

    [
      site_id: site.domain,
      funnel: %{
        id: funnel_query.funnel.id,
        name: funnel_query.funnel.name,
        type: funnel_query.funnel.funnel_type
      },
      date_range: date_range(funnel_query.utc_time_range, funnel_query.timezone)
    ] ++ comparison_date_range_kw ++ [filters: funnel_query.filters]
  end

  defp date_range(%DateTimeRange{first: first, last: last}, timezone) do
    [to_iso8601(first, timezone), to_iso8601(last, timezone)]
  end

  defp to_iso8601(datetime, timezone) do
    datetime
    |> DateTime.shift_zone!(timezone)
    |> DateTime.to_iso8601(:extended)
  end
end

defimpl Jason.Encoder, for: Plausible.Stats.FunnelQuery.Result do
  def encode(
        %Plausible.Stats.FunnelQuery.Result{
          results: results,
          comparison_results: comparison_results,
          query: query
        },
        opts
      ) do
    if comparison_results do
      Jason.OrderedObject.new(
        results: results,
        comparison_results: comparison_results,
        query: query
      )
    else
      Jason.OrderedObject.new(results: results, query: query)
    end
    |> Jason.Encoder.encode(opts)
  end
end
