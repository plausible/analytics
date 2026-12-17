defmodule PlausibleWeb.Plugs.RecordApiRequest do
  @moduledoc """
  Records each REST API request in `Plausible.ApiRequestLog` when the
  response is sent, including errors from later plugs.

  The credential and site come from `:credential_context`, or from
  `:current_credential` and the verified `:site`. The request is recorded
  under the credential's team. A legacy key has no team, so it uses the
  site's team. Without a team or site, `0` is recorded. A 2xx is billable,
  unless a super admin made it. A 429 is not recorded.
  """

  import Plug.Conn

  alias Plausible.ApiRequestLog
  alias Plausible.Auth
  alias Plausible.Auth.CredentialContext

  def init(opts), do: opts

  def call(conn, _opts) do
    register_before_send(conn, &record/1)
  end

  defp record(%{status: 429} = conn), do: conn

  defp record(
         %{assigns: %{credential_context: %CredentialContext{credential: credential, site: site}}} =
           conn
       ),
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
