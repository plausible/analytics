defmodule PlausibleWeb.Plugs.RecordApiRequest do
  @moduledoc """
  Records each REST API request in `Plausible.ApiRequestLog` when the
  response is sent, including errors from later plugs.

  The request is recorded under the team of `:current_credential`. A
  legacy key has no team, so it uses the team of the verified `:site`.
  Without a team, the request is recorded with team `0`. The verified
  `:site` is recorded too, or `0` without one. A 2xx is billable, unless a
  super admin made it.
  """

  import Plug.Conn

  alias Plausible.ApiRequestLog
  alias Plausible.Auth
  alias Plausible.Auth.Access

  def init(opts), do: opts

  def call(conn, _opts) do
    register_before_send(conn, &record/1)
  end

  defp record(%{assigns: %{access: %Access{credential: credential, site: site}}} = conn),
    do: record(conn, credential, site)

  defp record(%{assigns: %{current_credential: credential}} = conn),
    do: record(conn, credential, conn.assigns[:site])

  defp record(conn), do: conn

  defp record(conn, credential, site) do
    ApiRequestLog.record(%{
      team_id: team_id(credential, site),
      site_id: site && site.id,
      credential: credential,
      interface: :rest,
      operation: operation(conn),
      tool: conn.assigns[:tool],
      status: conn.status,
      billable: conn.status in 200..299 and not Auth.super_admin?(credential.user_id),
      request_id: conn |> get_resp_header("x-request-id") |> List.first(),
      user_agent: conn |> get_req_header("user-agent") |> List.first("")
    })

    conn
  end

  defp team_id(%{team_id: team_id}, _site) when is_integer(team_id), do: team_id
  defp team_id(_credential, %{team_id: team_id}), do: team_id
  defp team_id(_credential, nil), do: nil

  defp operation(conn) do
    %{route: route} =
      Phoenix.Router.route_info(
        conn.private.phoenix_router,
        conn.method,
        conn.path_info,
        conn.host
      )

    "#{conn.method} #{route}"
  end
end
