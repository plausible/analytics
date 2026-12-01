defmodule Plausible.ApiRequestLog do
  @moduledoc """
  Log of the API requests made with a credential, kept to measure API usage
  per team for billing.

  A request is billable when it succeeded and its operation is billable,
  unless a super admin made it. Every REST operation is billable. For MCP,
  only `tools/call` is.

  See `Plausible.ApiRequestLog.Entry` for what each request records.
  """

  require Logger

  alias Plausible.ApiRequestLog.Entry
  alias Plausible.ApiRequestLog.WriteBuffer
  alias Plausible.Auth
  alias Plausible.Auth.{ApiKey, User}
  alias Plausible.OAuth.Grant

  @type attrs() :: %{
          team_id: pos_integer() | nil,
          site_id: pos_integer() | nil,
          credential: ApiKey.t() | Grant.t(),
          interface: :rest | :mcp,
          operation: String.t(),
          tool: String.t() | nil,
          status: non_neg_integer(),
          # The request did the work the caller asked for
          succeeded: boolean(),
          request_id: String.t(),
          user_agent: String.t()
        }

  @doc """
  Records one API request. Writes are batched and asynchronous.

  Does nothing when the `:record_api_requests` flag is off for the user who
  owns the credential.

  Recording is best-effort. A failure is logged, so it never fails the
  request.
  """
  @spec record(attrs()) :: :ok
  def record(attrs) do
    if FunWithFlags.enabled?(:record_api_requests, for: %User{id: attrs.credential.user_id}) do
      attrs
      |> Map.put(:billable, billable?(attrs))
      |> Map.delete(:succeeded)
      |> Entry.new()
      |> WriteBuffer.insert()
    else
      :ok
    end
  rescue
    e ->
      Logger.error(
        "Failed to record API request:\n\n  " <> Exception.format(:error, e, __STACKTRACE__),
        crash_reason: {e, __STACKTRACE__}
      )

      :ok
  end

  defp billable?(attrs) do
    attrs.succeeded and billable_operation?(attrs) and
      not Auth.super_admin?(attrs.credential.user_id)
  end

  defp billable_operation?(%{interface: :rest}), do: true

  defp billable_operation?(%{interface: :mcp, operation: operation}),
    do: operation == "tools/call"
end
