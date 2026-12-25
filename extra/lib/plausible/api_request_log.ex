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
  Returns the team's billable request count for each of the last 24 UTC hours,
  oldest first.
  """
  @spec usage_by_hour(Plausible.Teams.Team.t(), DateTime.t()) ::
          [%{hour: DateTime.t(), count: non_neg_integer()}]
  def usage_by_hour(team, now \\ DateTime.utc_now(:second)) do
    current_hour = Times.beginning_of_hour(now)
    hours = for offset <- -23..0, do: DateTime.add(current_hour, offset, :hour)

    counts =
      from(e in billable_in(team, hd(hours), next_hour(current_hour)),
        group_by: selected_as(:hour),
        select:
          {selected_as(type(fragment("toStartOfHour(?)", e.timestamp), :utc_datetime), :hour),
           count()}
      )
      |> Plausible.ClickhouseRepo.all()
      |> Map.new()

    for hour <- hours, do: %{hour: hour, count: Map.get(counts, hour, 0)}
  end

  @doc """
  Returns the team's billable request counts per credential and per site
  in the given UTC hour, most requests first.
  """
  @spec usage_breakdown(Plausible.Teams.Team.t(), DateTime.t()) :: %{
          per_credential: [%{type: String.t(), label: String.t(), count: pos_integer()}],
          per_site: [%{site_id: pos_integer() | nil, count: pos_integer()}]
        }
  def usage_breakdown(team, hour) do
    base = billable_in(team, hour, next_hour(hour))

    per_credential =
      from(e in base,
        group_by: [e.credential_type, e.credential_id, e.credential_label],
        order_by: [desc: count(), asc: e.credential_type, asc: e.credential_id],
        select: %{type: e.credential_type, label: e.credential_label, count: count()}
      )
      |> Plausible.ClickhouseRepo.all()

    per_site =
      from(e in base,
        group_by: e.site_id,
        order_by: [desc: count(), asc: e.site_id == 0, asc: e.site_id],
        select: %{site_id: fragment("nullIf(?, 0)", e.site_id), count: count()}
      )
      |> Plausible.ClickhouseRepo.all()

    %{per_credential: per_credential, per_site: per_site}
  end

  defp billable_in(team, starts_at, ends_at) do
    from(e in Entry,
      where:
        e.billable == true and e.team_id == ^team.id and e.timestamp >= ^starts_at and
          e.timestamp < ^ends_at
    )
  end

  defp next_hour(hour), do: DateTime.add(hour, 1, :hour)
end
