defmodule PlausibleWeb.Api.ExternalQueryApiController do
  @moduledoc false

  use PlausibleWeb, :controller
  use PlausibleWeb.Plugs.ErrorHandler

  alias Plausible.Operation
  alias Plausible.Operation.{InputSchemaError, QueryStats}
  alias Plausible.Stats.QueryError
  alias PlausibleWeb.Api.Helpers, as: H

  def query(conn, params) do
    context = %Operation.Context{
      user: conn.assigns.current_user,
      team: credential_team(conn),
      site: conn.assigns.site,
      now: conn.private[:now],
      debug_metadata: debug_metadata(conn)
    }

    case Operation.run(QueryStats, context, params) do
      {:ok, results} ->
        json(conn, results)

      {:error, :site_not_found} ->
        Plausible.OpenTelemetry.add_error_attribute(:site_not_found)
        H.not_found(conn, "Site could not be found")

      {:error, :site_locked} ->
        Plausible.OpenTelemetry.add_error_attribute(:site_locked)

        H.payment_required(
          conn,
          "This Plausible site is locked due to missing active subscription. In order to access it, the site owner should subscribe to a suitable plan"
        )

      {:error, %InputSchemaError{code: code, message: message}} ->
        Plausible.OpenTelemetry.add_error_attribute(code)
        H.bad_request(conn, message)

      {:error, %QueryError{code: code, message: message}} ->
        Plausible.OpenTelemetry.add_error_attribute(code)
        H.bad_request(conn, message)
    end
  end

  def schema(conn, _params) do
    json(conn, QueryStats.input_schema())
  end

  # The docs use a session, which does not limit the user to one team.
  defp credential_team(%{assigns: %{current_credential: api_key}}), do: api_key.team
  defp credential_team(_conn), do: nil
end
