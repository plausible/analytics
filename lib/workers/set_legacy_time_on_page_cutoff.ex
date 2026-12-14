defmodule Plausible.Workers.SetLegacyTimeOnPageCutoff do
  @moduledoc """
  Sets sites `legacy_time_on_page_cutoff` depending on whether they have
  sent us engagement data in the past.
  """

  use Plausible.Repo
  use Plausible.ClickhouseRepo
  use Oban.Worker, queue: :legacy_time_on_page_cutoff

  import Ecto.Query

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    cutoff_date = Map.get(args, "cutoff_date", Date.utc_today())

    {small_sites, large_sites} =
      sites_with_engagement_data(cutoff_date)
      |> filter_sites_needing_update()

    to_update = small_sites ++ large_sites

    if length(to_update) > 0 do
      Logger.notice(
        "Setting legacy_time_on_page_cutoff for #{length(to_update)} sites (#{length(small_sites)} small, #{length(large_sites)} large)"
      )

      {count, _} =
        Repo.update_all(
          from(s in Plausible.Site.regular(),
            where: s.id in ^to_update,
            where: is_nil(s.legacy_time_on_page_cutoff)
          ),
          set: [legacy_time_on_page_cutoff: cutoff_date]
        )

      Logger.notice(
        "Successfully set legacy_time_on_page_cutoff=#{cutoff_date} for #{count} sites"
      )
    else
      Logger.debug("No sites legacy_time_on_page_cutoff needs updating")
    end

    :ok
  end

  defp sites_with_engagement_data(cutoff_date) do
    cutoff = cutoff_date |> to_date() |> NaiveDateTime.new!(~T[00:00:00])
    window_start = NaiveDateTime.add(cutoff, -48, :hour)
    window_end = NaiveDateTime.add(cutoff, -24, :hour)

    site_info_q =
      from(
        e in "events_v2",
        where: e.timestamp >= ^window_start,
        where: e.timestamp < ^window_end,
        group_by: e.site_id,
        select: %{
          site_id: e.site_id,
          hours_with_engagement:
            fragment(
              "count(DISTINCT date_trunc('hour', timestamp)) FILTER (WHERE name = 'engagement' AND engagement_time > 0)"
            ),
          is_small_site: fragment("count(*) < 2000")
        }
      )

    q =
      from(
        s in subquery(site_info_q),
        select: %{
          small_sites:
            fragment(
              "COALESCE(array_agg(site_id) FILTER (WHERE is_small_site AND hours_with_engagement > 0), '{}')"
            ),
          large_sites:
            fragment(
              "COALESCE(array_agg(site_id) FILTER (WHERE NOT is_small_site AND hours_with_engagement = 24), '{}')"
            )
        }
      )

    result = ClickhouseRepo.one(q)

    {MapSet.new(result.small_sites), MapSet.new(result.large_sites)}
  end

  defp to_date(%Date{} = date), do: date
  defp to_date(date) when is_binary(date), do: Date.from_iso8601!(date)

  defp filter_sites_needing_update({small_sites, large_sites}) do
    needing_update =
      from(s in Plausible.Site.regular(),
        where: is_nil(s.legacy_time_on_page_cutoff),
        select: s.id
      )
      |> Repo.all()
      |> MapSet.new()

    {
      small_sites |> MapSet.intersection(needing_update) |> MapSet.to_list(),
      large_sites |> MapSet.intersection(needing_update) |> MapSet.to_list()
    }
  end
end
