defmodule PlausibleWeb.Api.Helpers do
  @moduledoc """
  Helper functions for API controllers.
  """

  import Plug.Conn

  def unauthorized(conn, msg) do
    conn
    |> put_status(401)
    |> Phoenix.Controller.json(%{error: msg})
    |> halt()
  end

  def not_enough_permissions(conn, msg) do
    conn
    |> put_status(403)
    |> Phoenix.Controller.json(%{error: msg})
    |> halt()
  end

  def bad_request(conn, msg, extra \\ %{}) do
    payload = Map.merge(extra, %{error: msg})

    conn
    |> put_status(400)
    |> Phoenix.Controller.json(payload)
    |> halt()
  end

  def not_found(conn, msg) do
    conn
    |> put_status(404)
    |> Phoenix.Controller.json(%{error: msg})
    |> halt()
  end

  def too_many_requests(conn, msg) do
    conn
    |> put_status(429)
    |> Phoenix.Controller.json(%{error: msg})
    |> halt()
  end

  @doc """
  Runs a `Plausible.Operation` for the caller `AuthorizePublicAPI` authorized,
  and renders the result. Super admins skip the site checks with
  `permit_super_admins?: true`.
  """
  def run_operation(conn, operation, input, opts \\ []) do
    user = conn.assigns.current_user

    context = %Plausible.Operation.Context{
      user: user,
      team: conn.assigns.current_team,
      site: conn.assigns[:site],
      team_role: conn.assigns[:team_role],
      guest_role: conn.assigns[:guest_role],
      super_admin?:
        Keyword.get(opts, :permit_super_admins?, false) and Plausible.Auth.super_admin?(user),
      now: conn.private[:now],
      debug_metadata:
        if(conn.assigns[:site],
          do: PlausibleWeb.ControllerHelpers.debug_metadata(conn),
          else: %{}
        )
    }

    case Plausible.Operation.run(operation, context, input) do
      {:ok, result} ->
        Phoenix.Controller.json(conn, result)

      {:error, {:invalid_input, code, message}} ->
        Plausible.OpenTelemetry.add_error_attribute(code)
        bad_request(conn, message)

      {:error, :site_not_found} ->
        not_found(conn, "Site could not be found")

      {:error, :team_locked} ->
        payment_required(
          conn,
          "This Plausible site is locked due to missing active subscription. In order to access it, the site owner should subscribe to a suitable plan"
        )
    end
  end

  def payment_required(conn, msg) do
    conn
    |> put_status(402)
    |> Phoenix.Controller.json(%{error: msg})
    |> halt()
  end
end
