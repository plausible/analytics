defmodule PlausibleWeb.Api.ExternalQueryApiController do
  @moduledoc false

  use PlausibleWeb, :controller
  use PlausibleWeb.Plugs.ErrorHandler

  alias Plausible.Operation.Context
  alias Plausible.Stats.Operations.QueryStats
  alias PlausibleWeb.Api.Helpers, as: H

  def query(conn, params) do
    H.run_operation(conn, QueryStats, params, permit_super_admins?: true)
  end

  # `AuthorizeSiteAccess` authorizes the docs' requests.
  def docs_query(conn, params) do
    context = %Context{
      site: conn.assigns.site,
      now: conn.private[:now],
      debug_metadata: debug_metadata(conn)
    }

    case QueryStats.call(context, params) do
      {:ok, results} ->
        json(conn, results)

      {:error, {:invalid_input, code, message}} ->
        Plausible.OpenTelemetry.add_error_attribute(code)

        conn
        |> put_status(400)
        |> json(%{error: message})
    end
  end

  def schema(conn, _params) do
    json(conn, Plausible.Stats.JSONSchema.raw_schema())
  end
end
