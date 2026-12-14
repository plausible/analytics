defmodule PlausibleWeb.Api.ExternalQueryApiController do
  @moduledoc false

  use PlausibleWeb, :controller
  use PlausibleWeb.Plugs.ErrorHandler

  alias Plausible.Operation.Context
  alias Plausible.Stats.Operations.QueryStats

  # Serves the docs, after `AuthorizeSiteAccess`. The Stats API serves
  # `QueryStats` through `PlausibleWeb.Api.RunOperation`.
  def query(conn, params) do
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
