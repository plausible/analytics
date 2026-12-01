defmodule PlausibleWeb.MCP.MCPController do
  @moduledoc """
  Model Context Protocol (MCP) endpoint over Streamable HTTP, implementing the
  stateless `2026-07-28` revision of the protocol. Clients on `2025-11-25`
  are served without sessions.
  """

  use Plausible
  use PlausibleWeb, :controller

  alias Plausible.OAuth.ProtectedResources
  alias PlausibleWeb.MCP.{Message, Protocol, RateLimit, Tools}
  alias PlausibleWeb.MCP.Message.{Notification, Request}
  alias PlausibleWeb.Plugs.AuthorizeOAuthAPI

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
      {conn, succeeded?} =
        if Protocol.legacy?(conn, message),
          do: handle_legacy_message(conn, message),
          else: handle_message(conn, message)

      record_request(conn, message, succeeded?)
      send_resp(conn)
    else
      {:error, :invalid_message} ->
        conn
        |> Protocol.error_response(nil, Protocol.invalid_request(), false)
        |> send_resp()

      {:error, %Plug.Conn{} = conn} ->
        send_resp(conn)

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

  defp authorize_and_rate_limit(conn, %Request{method: method}) when method in @public_methods,
    do: {:ok, conn}

  defp authorize_and_rate_limit(conn, message) do
    case AuthorizeOAuthAPI.call(conn, resource: @resource) do
      %Plug.Conn{halted: true} = conn -> {:halted, conn}
      conn -> RateLimit.check(conn, message)
    end
  end

  on_ee do
    defp record_request(%{assigns: %{current_credential: grant}} = conn, message, succeeded?) do
      Plausible.ApiRequestLog.record(%{
        team_id: grant.team_id,
        site_id: site_id(conn),
        credential: grant,
        interface: :mcp,
        operation: message.method,
        tool: conn.assigns[:tool],
        status: conn.status,
        succeeded: succeeded?,
        request_id: conn |> get_resp_header("x-request-id") |> List.first(),
        user_agent: conn |> get_req_header("user-agent") |> List.first("")
      })
    end

    defp record_request(_conn, _message, _succeeded?), do: :ok

    defp site_id(%{assigns: %{site: site}}), do: site.id
    defp site_id(_conn), do: nil
  else
    defp record_request(_conn, _message, _succeeded?), do: :ok
  end

  defp handle_message(conn, %Request{} = request) do
    case Protocol.validate_request(conn, request) do
      :ok -> dispatch(conn, request, false)
      {:error, error} -> {Protocol.error_response(conn, request.id, error, false), false}
    end
  end

  defp handle_message(conn, %Notification{}),
    do: {Protocol.error_response(conn, nil, Protocol.invalid_request(), false), false}

  defp handle_legacy_message(conn, %Request{method: "initialize"} = request),
    do: legacy_dispatch(conn, request)

  defp handle_legacy_message(conn, %Request{} = request) do
    case Protocol.validate_legacy_request(conn) do
      :ok -> legacy_dispatch(conn, request)
      {:error, error} -> {Protocol.error_response(conn, request.id, error, false), false}
    end
  end

  defp handle_legacy_message(conn, %Notification{}) do
    case Protocol.validate_legacy_request(conn) do
      :ok -> {resp(conn, 202, ""), true}
      {:error, error} -> {Protocol.error_response(conn, nil, error, false), false}
    end
  end

  defp dispatch(conn, %Request{method: "server/discover", id: id}, _legacy?) do
    {Protocol.success_response(conn, id, cacheable(discover_result())), true}
  end

  defp dispatch(conn, %Request{method: "tools/list", id: id}, _legacy?) do
    {Protocol.success_response(conn, id, cacheable(%{tools: Tools.list()})), true}
  end

  defp dispatch(conn, %Request{method: "tools/call", id: id, params: params}, legacy?) do
    name = params["name"]

    case Tools.fetch(name) do
      {:ok, tool} ->
        case Tools.call(conn, tool, params["arguments"]) do
          {:ok, value, conn} ->
            conn =
              Protocol.success_response(conn, id, %{
                content: [Protocol.text_content(value)],
                isError: false
              })

            {conn, true}

          {:insufficient_scope, scope} ->
            Plausible.OpenTelemetry.add_error_attribute(:insufficient_scope)

            conn =
              conn
              |> put_resp_header(
                "www-authenticate",
                AuthorizeOAuthAPI.challenge(@resource, scope)
              )
              |> Protocol.json_resp(403, %{error: "insufficient_scope"})

            {conn, false}

          # Re-authorizing cannot fix these errors, so they stay tool errors
          # that the model can relay to the user.
          {:error, code, message, conn} ->
            Plausible.OpenTelemetry.add_error_attribute(code)

            conn =
              Protocol.success_response(conn, id, %{
                content: [Protocol.text_content(message)],
                isError: true
              })

            {conn, false}
        end

      :error ->
        {Protocol.error_response(conn, id, Protocol.unknown_tool(), legacy?), false}
    end
  end

  defp dispatch(conn, %Request{id: id}, legacy?) do
    {Protocol.error_response(conn, id, Protocol.method_not_found(), legacy?), false}
  end

  defp legacy_dispatch(conn, %Request{method: "initialize", id: id, params: params}) do
    version = Protocol.legacy_version(params["protocolVersion"])

    conn =
      Protocol.success_response(conn, id, %{
        protocolVersion: version,
        capabilities: %{tools: %{}},
        serverInfo: Protocol.server_info(),
        instructions: instructions()
      })

    {conn, true}
  end

  defp legacy_dispatch(conn, %Request{method: "ping", id: id}),
    do: {Protocol.json_resp(conn, 200, %{jsonrpc: "2.0", id: id, result: %{}}), true}

  # Legacy clients treat any non-2xx status as a transport error, so JSON-RPC errors go out with 200.
  defp legacy_dispatch(conn, request), do: dispatch(conn, request, true)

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
end
