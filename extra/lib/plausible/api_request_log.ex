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
  Returns how many billable requests the team made in the current UTC hour.
  Writes are buffered, so the count can be up to a minute behind.
  """
  @spec billable_requests_this_hour(Plausible.Teams.Team.t(), DateTime.t()) :: non_neg_integer()
  def billable_requests_this_hour(team, now \\ DateTime.utc_now(:second)) do
    from(e in billable_this_hour(now),
      where: e.team_id == ^team.id,
      select: count()
    )
    |> Plausible.ClickhouseRepo.one()
  end

  @doc """
  Returns how many billable requests each team made in the current UTC hour.
  Writes are buffered, so the counts can be up to a minute behind.
  """
  @spec billable_requests_this_hour_by_team(DateTime.t()) ::
          [{pos_integer(), non_neg_integer()}]
  def billable_requests_this_hour_by_team(now \\ DateTime.utc_now(:second)) do
    from(e in billable_this_hour(now),
      where: e.team_id != 0,
      group_by: e.team_id,
      select: {e.team_id, count()}
    )
    |> Plausible.ClickhouseRepo.all()
  end

  defp billable_this_hour(now) do
    from(e in Entry,
      where: e.billable == true and e.timestamp >= ^Times.beginning_of_hour(now)
    )
  end
end
