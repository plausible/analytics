defmodule Plausible.Stats.FunnelQuery.Builder do
  @moduledoc """
  Builds a `%FunnelQuery{}` from `%FunnelQuery.ParsedParams{}`.
  """

  alias Plausible.{Funnel, Funnels, Segments}
  alias Plausible.Stats.{Comparisons, Filters, FunnelQuery, QueryError, QueryPeriod, Sampling}
  alias Plausible.Stats.FunnelQuery.ParsedParams
  alias Plausible.Stats.Goal.Revenue

  def build(site, params, debug_metadata \\ %{})

  def build(site, %ParsedParams{} = params, debug_metadata) do
    with :ok <- validate_not_consolidated_view(site),
         {:ok, funnel} <- get_funnel(site, params),
         {:ok, filters} <- Segments.Filters.preload_and_resolve(site, params.filters),
         :ok <- validate_no_goal_filters(filters),
         :ok <- validate_no_page_filters(filters),
         :ok <- validate_filters(site, filters),
         :ok <- validate_not_realtime(params.input_date_range) do
      now = params.now || DateTime.utc_now(:second)

      funnel_query = %FunnelQuery{
        site_id: site.id,
        funnel: funnel,
        input_date_range: params.input_date_range,
        utc_time_range:
          QueryPeriod.build_utc_range_for_site(
            params.input_date_range,
            site,
            params.relative_date,
            now
          ),
        filters: filters,
        include: params.include,
        timezone: site.timezone,
        now: now,
        site_native_stats_start_at: site.native_stats_start_at,
        debug_metadata: debug_metadata
      }

      sample_rate = Sampling.sample_rate(FunnelQuery.to_core(funnel_query))

      {:ok,
       struct!(funnel_query,
         sample_rate: sample_rate,
         comparison_utc_time_range: comparison_utc_time_range(funnel_query),
         revenue_available: Revenue.available?(site)
       )}
    end
  end

  def build(site, params, debug_metadata) when is_list(params) do
    build(site, struct!(ParsedParams, params), debug_metadata)
  end

  def build!(site, params, debug_metadata \\ %{}) do
    case build(site, params, debug_metadata) do
      {:ok, funnel_query} ->
        funnel_query

      {:error, %QueryError{message: message}} ->
        raise "Failed to build funnel query: #{inspect(message)}"
    end
  end

  defp validate_not_consolidated_view(site) do
    if Plausible.Sites.consolidated?(site) do
      {:error,
       %QueryError{
         code: :unavailable_for_consolidated_view,
         message: "Funnels are unavailable for a consolidated view."
       }}
    else
      :ok
    end
  end

  defp get_funnel(_site, %ParsedParams{funnel: %Funnel{} = funnel}), do: {:ok, funnel}

  defp get_funnel(site, %ParsedParams{funnel_id: funnel_id}) do
    case Funnels.get(site, funnel_id) do
      %Funnel{} = funnel ->
        {:ok, funnel}

      nil ->
        {:error, %QueryError{code: :funnel_not_found, message: "Funnel not found."}}
    end
  end

  # Must run before `Filters.Validations.validate_toplevel_only/1`, which would
  # otherwise reject a nested goal filter with a misleading message.
  defp validate_no_goal_filters(filters) do
    if Filters.filtering_on_dimension?(filters, "event:goal") do
      {:error,
       %QueryError{
         code: :goal_filter,
         message: "Invalid filters. Funnels cannot be filtered by goals."
       }}
    else
      :ok
    end
  end

  defp validate_no_page_filters(filters) do
    if Filters.filtering_on_dimension?(filters, "event:page") do
      {:error,
       %QueryError{
         code: :page_filter,
         message: "Invalid filters. Funnels cannot be filtered by pages."
       }}
    else
      :ok
    end
  end

  defp validate_filters(site, filters) do
    allowed_props = Plausible.Props.allowed_for(site, bypass_setup?: true)

    with :ok <- Filters.Validations.validate_custom_props_access(filters, allowed_props),
         :ok <- Filters.Validations.validate_case_sensitive_modifier(filters),
         :ok <- Filters.Validations.validate_toplevel_only(filters) do
      Filters.Validations.validate_behavioral(filters)
    end
  end

  defp validate_not_realtime(input_date_range)
       when input_date_range in [:realtime, :realtime_30m] do
    {:error,
     %QueryError{
       code: :realtime_date_range,
       message: "Invalid date_range. Funnels are not available for the realtime period."
     }}
  end

  defp validate_not_realtime(_input_date_range), do: :ok

  defp comparison_utc_time_range(%FunnelQuery{include: %{compare: nil}}), do: nil

  defp comparison_utc_time_range(%FunnelQuery{include: include} = funnel_query) do
    Comparisons.get_comparison_utc_time_range(
      FunnelQuery.to_core(funnel_query),
      include.compare,
      include.compare_match_day_of_week
    )
  end
end
