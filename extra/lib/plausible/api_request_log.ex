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
    start_of_hour = %{now | minute: 0, second: 0, microsecond: {0, 0}}

    from(e in Entry,
      where: e.team_id == ^team.id and e.billable == true and e.timestamp >= ^start_of_hour,
      select: count()
    )
    |> Plausible.ClickhouseRepo.one()
  end
end
