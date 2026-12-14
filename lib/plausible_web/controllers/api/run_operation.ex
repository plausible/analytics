defmodule PlausibleWeb.Api.RunOperation do
  @moduledoc """
  Serves a `Plausible.Operation` over the REST API, after
  `PlausibleWeb.Plugs.AuthorizePublicAPI`:

      operation :get, "/:site_id", Plausible.Sites.Operations.GetSite

  Super admins skip the site checks on routes with
  `assigns: %{permit_super_admins?: true}`.
  """

  @doc """
  Routes to `operation`, assigning its scope as the `:api_scope` that
  `AuthorizePublicAPI` checks, and its name as the `:tool` for tracing.
  """
  defmacro operation(verb, path, operation, options \\ []) do
    quote do
      match unquote(verb),
            unquote(path),
            PlausibleWeb.Api.RunOperation,
            unquote(operation),
            unquote(options)
            # The scope's alias must not prefix this module.
            |> Keyword.put(:alias, false)
            |> Keyword.update(
              :assigns,
              %{api_scope: unquote(operation).scope(), tool: unquote(operation).name()},
              &Map.merge(&1, %{
                api_scope: unquote(operation).scope(),
                tool: unquote(operation).name()
              })
            )
    end
  end

  import PlausibleWeb.ControllerHelpers, only: [debug_metadata: 1]

  alias Plausible.Operation
  alias PlausibleWeb.Api.Helpers, as: H

  def init(operation), do: operation

  def call(conn, operation) do
    # Read by `debug_metadata/1`; only controllers get them from the router.
    conn =
      conn
      |> Plug.Conn.put_private(:phoenix_controller, __MODULE__)
      |> Plug.Conn.put_private(:phoenix_action, operation.name())

    case Operation.run(operation, context(conn), input(conn, operation)) do
      {:ok, result} -> Phoenix.Controller.json(conn, result)
      {:error, error} -> render_error(conn, error)
    end
  end

  defp context(conn) do
    %Operation.Context{
      user: conn.assigns.current_user,
      team: conn.assigns.current_team,
      site: conn.assigns[:site],
      team_role: conn.assigns[:team_role],
      guest_role: conn.assigns[:guest_role],
      super_admin?:
        conn.assigns[:permit_super_admins?] == true and
          Plausible.Auth.super_admin?(conn.assigns.current_user),
      now: conn.private[:now],
      debug_metadata: if(conn.assigns[:site], do: debug_metadata(conn), else: %{})
    }
  end

  # Query strings only carry strings, so integer properties are cast.
  defp input(%Plug.Conn{method: "GET"} = conn, operation) do
    properties =
      Map.new(operation.input_schema()[:properties] || %{}, fn {k, v} -> {to_string(k), v} end)

    conn.query_params
    |> Map.take(Map.keys(properties))
    |> Map.new(fn {k, v} -> {k, cast(v, properties[k])} end)
    |> Map.merge(conn.path_params)
  end

  defp input(conn, _operation), do: Map.merge(conn.body_params, conn.path_params)

  defp cast(value, %{type: "integer"}) do
    case Integer.parse(value) do
      {integer, ""} -> integer
      _ -> value
    end
  end

  defp cast(value, _property), do: value

  defp render_error(conn, {:invalid_input, code, message}) do
    Plausible.OpenTelemetry.add_error_attribute(code)
    H.bad_request(conn, message)
  end

  defp render_error(conn, :site_not_found), do: H.not_found(conn, "Site could not be found")

  defp render_error(conn, :team_locked) do
    H.payment_required(
      conn,
      "This Plausible site is locked due to missing active subscription. In order to access it, the site owner should subscribe to a suitable plan"
    )
  end
end
