defmodule PlausibleWeb.MCP.MCPController do
  @moduledoc """
  Model Context Protocol (MCP) endpoint over Streamable HTTP, implementing the
  stateless `2026-07-28` revision of the protocol. Clients on `2025-11-25`
  are served without sessions.
  """

  use Plausible
  use PlausibleWeb, :controller

  alias Plausible.Auth.CredentialContext
  alias Plausible.OAuth
  alias Plausible.OAuth.ProtectedResources
  alias PlausibleWeb.MCP.{Message, Protocol, RateLimit, Response, Tools}
  alias PlausibleWeb.MCP.Message.{Notification, Request}
  alias PlausibleWeb.Plugs.AuthenticateOAuthToken

  require Logger

  @resource ProtectedResources.mcp()

  @public_methods ["server/discover"]

  @cache_ttl_ms :timer.minutes(5)
  @cache_scope "public"

  @doc """
  Answers a single JSON-RPC request (https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#sending-messages).
  """
  def handle(conn, _params) do
    with {:ok, message} <- Message.parse(conn.body_params),
         conn = assign_tool(conn, message),
         {:ok, conn} <- authorize_and_rate_limit(conn, message) do
      conn = assign_site(conn, message)

      response =
        if Protocol.legacy?(conn, message),
          do: handle_legacy_message(conn, message),
          else: handle_message(conn, message)

      record_request(conn, message, response)
      send_response(conn, response)
    else
      {:error, :invalid_message} ->
        send_response(conn, Protocol.error_response(nil, Protocol.invalid_request()))

      {:error, %Response{} = response} ->
        send_response(conn, response)

      {:halted, conn} ->
        conn
    end
  end

  @doc """
  Rejects `GET` and `DELETE`. We use no sessions and no server-sent stream, so `405` is the
  response the spec allows (https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#listening-for-messages-from-the-server).
  """
  def not_supported(conn, _params) do
    conn
    |> put_resp_header("allow", "POST")
    |> put_status(405)
    |> json(%{error: "method_not_allowed", error_description: "Use POST for MCP."})
  end

  defp assign_tool(conn, %Request{method: "tools/call", params: %{"name" => name}}) do
    case Tools.fetch(name) do
      {:ok, _tool} ->
        Plausible.OpenTelemetry.add_tool_attribute(name)
        assign(conn, :tool, name)

      :error ->
        conn
    end
  end

  defp assign_tool(conn, _message), do: conn

  defp assign_site(conn, %Request{method: "tools/call", params: %{"name" => name} = params}) do
    case Tools.fetch(name) do
      {:ok, tool} -> Tools.assign_site(conn, tool, params["arguments"])
      :error -> conn
    end
  end

  defp assign_site(conn, _message), do: conn

  defp authorize_and_rate_limit(conn, %Request{method: method}) when method in @public_methods,
    do: {:ok, conn}

  defp authorize_and_rate_limit(conn, message) do
    with {:ok, conn} <- authenticate(conn),
         {:ok, conn} <- resolve_credential_context(conn) do
      check_rate_limit(conn, message)
    end
  end

  defp authenticate(conn) do
    case AuthenticateOAuthToken.call(conn, resource: @resource) do
      %Plug.Conn{halted: true} = conn -> {:halted, conn}
      conn -> {:ok, conn}
    end
  end

  defp resolve_credential_context(%{assigns: %{credential_context: credential_context}} = conn) do
    with {:ok, credential_context} <-
           CredentialContext.resolve_credential_team(credential_context),
         :ok <- CredentialContext.require_team_role(credential_context, OAuth.roles_with_oauth()) do
      updated_grant = Plausible.LastUsedAt.record_use!(credential_context.credential)
      credential_context = struct!(credential_context, credential: updated_grant)

      {:ok, assign(conn, :credential_context, credential_context)}
    else
      {:error, _} -> {:halted, AuthenticateOAuthToken.invalid_token(conn, @resource)}
    end
  end

  defp check_rate_limit(conn, message) do
    with :ok <- RateLimit.check(conn.assigns.credential_context, message) do
      {:ok, conn}
    end
  end

  on_ee do
    defp record_request(
           %{assigns: %{credential_context: %{credential: grant}}} = conn,
           message,
           response
         ) do
      Plausible.ApiRequestLog.record(%{
        team_id: grant.team_id,
        site_id: site_id(conn),
        credential: grant,
        interface: :mcp,
        operation: message.method,
        tool: conn.assigns[:tool],
        status: response.status,
        billable: Protocol.tool_success?(response),
        request_id: conn |> get_resp_header("x-request-id") |> List.first(),
        user_agent: conn |> get_req_header("user-agent") |> List.first("")
      })
    end

    defp record_request(_conn, _message, _response), do: :ok

    defp site_id(%{assigns: %{credential_context: %{site: %{id: id}}}}), do: id
    defp site_id(_conn), do: nil
  else
    defp record_request(_conn, _message, _response), do: :ok
  end

  defp handle_message(conn, %Request{} = request) do
    case Protocol.validate_request(conn, request) do
      :ok -> dispatch(conn, request)
      {:error, error} -> Protocol.error_response(request.id, error)
    end
  end

  defp handle_message(_conn, %Notification{}),
    do: Protocol.error_response(nil, Protocol.invalid_request())

  defp handle_legacy_message(conn, %Request{method: "initialize"} = request),
    do: legacy_dispatch(conn, request)

  defp handle_legacy_message(conn, %Request{} = request) do
    case Protocol.validate_legacy_request(conn) do
      :ok -> legacy_dispatch(conn, request)
      {:error, error} -> Protocol.error_response(request.id, error)
    end
  end

  defp handle_legacy_message(conn, %Notification{}) do
    case Protocol.validate_legacy_request(conn) do
      :ok -> %Response{status: 202}
      {:error, error} -> Protocol.error_response(nil, error)
    end
  end

  defp dispatch(_conn, %Request{method: "server/discover", id: id}) do
    Protocol.success_response(id, cacheable(discover_result()))
  end

  defp dispatch(_conn, %Request{method: "tools/list", id: id}) do
    Protocol.success_response(id, cacheable(%{tools: Tools.list()}))
  end

  defp dispatch(conn, %Request{method: "tools/call", id: id, params: params}) do
    name = params["name"]

    case Tools.fetch(name) do
      {:ok, tool} ->
        case Tools.call(conn, tool, params["arguments"]) do
          {:ok, value} ->
            Protocol.success_response(id, %{
              content: [Protocol.text_content(value)],
              isError: false
            })

          {:error, :insufficient_scope, scope} ->
            Plausible.OpenTelemetry.add_error_attribute(:insufficient_scope)

            %Response{
              status: 403,
              body: %{error: "insufficient_scope"},
              headers: [{"www-authenticate", AuthenticateOAuthToken.challenge(@resource, scope)}]
            }

          # Re-authorizing cannot fix these errors, so they stay tool errors
          # that the model can relay to the user.
          {:error, code, message} ->
            Plausible.OpenTelemetry.add_error_attribute(code)

            Protocol.success_response(id, %{
              content: [Protocol.text_content(message)],
              isError: true
            })
        end

      :error ->
        Protocol.error_response(id, Protocol.unknown_tool())
    end
  end

  defp dispatch(_conn, %Request{id: id}) do
    Protocol.error_response(id, Protocol.method_not_found())
  end

  defp legacy_dispatch(_conn, %Request{method: "initialize", id: id, params: params}) do
    version = Protocol.legacy_version(params["protocolVersion"])

    Protocol.success_response(id, %{
      protocolVersion: version,
      capabilities: %{tools: %{}},
      serverInfo: Protocol.server_info(),
      instructions: instructions()
    })
  end

  defp legacy_dispatch(_conn, %Request{method: "ping", id: id}),
    do: %Response{status: 200, body: %{jsonrpc: "2.0", id: id, result: %{}}}

  # Legacy clients treat any non-2xx status as a transport error, so JSON-RPC errors go out with 200.
  defp legacy_dispatch(conn, request) do
    case dispatch(conn, request) do
      %Response{body: %{error: %{}}} = response -> %{response | status: 200}
      %Response{} = response -> response
    end
  end

  defp cacheable(result) do
    Map.merge(result, %{ttlMs: @cache_ttl_ms, cacheScope: @cache_scope})
  end

  defp discover_result do
    %{
      supportedVersions: Protocol.supported_versions(),
      capabilities: %{tools: %{}},
      instructions: instructions()
    }
  end

  defp instructions do
    "#{Plausible.product_name()} MCP server. Use list_sites to discover the sites the authorized team can access, then query_stats to query their analytics."
  end

  defp send_response(conn, %Response{body: nil} = response) do
    conn
    |> merge_resp_headers(response.headers)
    |> send_resp(response.status, "")
  end

  defp send_response(conn, %Response{} = response) do
    conn
    |> merge_resp_headers(response.headers)
    |> put_status(response.status)
    |> json(response.body)
  end
end
