defmodule Plausible.ApiRequestLog do
  @moduledoc """
  Log of the API requests made with a credential, kept to measure API usage
  per team for billing.

  See `Plausible.ApiRequestLog.Entry` for what each request records.
  """

  require Logger

  import Ecto.Query

  alias Plausible.ApiRequestLog.Entry
  alias Plausible.ApiRequestLog.WriteBuffer
  alias Plausible.Times

  @doc """
  Records one API request. Writes are batched and asynchronous.

  Recording is best-effort. A failure is logged, so it never fails the
  request.
  """
  @spec record(Entry.attrs()) :: :ok
  def record(attrs) do
    attrs
    |> Entry.new()
    |> WriteBuffer.insert()
  rescue
    e ->
      Logger.error(
        "Failed to record API request:\n\n  " <> Exception.format(:error, e, __STACKTRACE__),
        crash_reason: {e, __STACKTRACE__}
      )

      :ok
  end

  @doc """
  Returns how many billable requests each team made in the current UTC hour.
  Writes are buffered, so the counts can be up to a minute behind.
  """
  @spec billable_requests_this_hour_by_team(DateTime.t()) ::
          [{pos_integer(), non_neg_integer()}]
  def billable_requests_this_hour_by_team(now \\ DateTime.utc_now(:second)) do
    from(e in Entry,
      where:
        e.billable == true and e.team_id != 0 and e.timestamp >= ^Times.beginning_of_hour(now),
      group_by: e.team_id,
      select: {e.team_id, count()}
    )
    |> Plausible.ClickhouseRepo.all()
  end

  @doc """
  Returns the team's billable requests for each of the last 24 UTC hours,
  oldest first. Each hour has the total count and the counts per credential
  and per site, most requests first.
  """
  @spec usage_by_hour(Plausible.Teams.Team.t(), DateTime.t()) :: [
          %{
            hour: DateTime.t(),
            count: non_neg_integer(),
            per_credential: [%{type: String.t(), label: String.t(), count: pos_integer()}],
            per_site: [%{site_id: pos_integer() | nil, count: pos_integer()}]
          }
        ]
  def usage_by_hour(team, now \\ DateTime.utc_now(:second)) do
    current_hour = Times.beginning_of_hour(now)
    hours = for offset <- -23..0, do: DateTime.add(current_hour, offset, :hour)

    rows_by_hour =
      from(e in Entry,
        where:
          e.billable == true and e.team_id == ^team.id and e.timestamp >= ^hd(hours) and
            e.timestamp < ^DateTime.add(current_hour, 1, :hour),
        group_by: [
          selected_as(:hour),
          e.credential_type,
          e.credential_id,
          e.credential_label,
          e.site_id
        ],
        select: %{
          hour:
            selected_as(type(fragment("toStartOfHour(?)", e.timestamp), :utc_datetime), :hour),
          type: e.credential_type,
          id: e.credential_id,
          label: e.credential_label,
          site_id: fragment("nullIf(?, 0)", e.site_id),
          count: count()
        }
      )
      |> Plausible.ClickhouseRepo.all()
      |> Enum.group_by(& &1.hour)

    for hour <- hours do
      rows = Map.get(rows_by_hour, hour, [])

      %{
        hour: hour,
        count: Enum.sum_by(rows, & &1.count),
        per_credential:
          rows
          |> sum_counts(&{&1.type, &1.id, &1.label})
          |> Enum.sort_by(fn {{type, id, _label}, count} -> {-count, type, id} end)
          |> Enum.map(fn {{type, _id, label}, count} ->
            %{type: type, label: label, count: count}
          end),
        per_site:
          rows
          |> sum_counts(& &1.site_id)
          |> Enum.sort_by(fn {site_id, count} -> {-count, is_nil(site_id), site_id} end)
          |> Enum.map(fn {site_id, count} -> %{site_id: site_id, count: count} end)
      }
    end
  end

  defp sum_counts(rows, key_fun) do
    rows
    |> Enum.group_by(key_fun, & &1.count)
    |> Enum.map(fn {key, counts} -> {key, Enum.sum(counts)} end)
  end
end
