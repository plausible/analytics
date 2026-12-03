defmodule Plausible.ApiRequestLog do
  @moduledoc """
  Log of the API requests made with a credential, kept to measure API usage
  per team for billing.

  See `Plausible.ApiRequestLog.Entry` for what each request records.
  """

  require Logger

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
end
