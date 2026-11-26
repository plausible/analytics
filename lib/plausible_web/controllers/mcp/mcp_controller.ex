defmodule PlausibleWeb.MCP.MCPController do
  @moduledoc """
  Model Context Protocol (MCP) endpoint over Streamable HTTP, implementing the
  stateless `2026-07-28` revision of the protocol. Clients on `2025-11-25`
  are served without sessions.
  """

  use PlausibleWeb, :controller

  alias Plausible.OAuth.ProtectedResources
  alias PlausibleWeb.Api.Helpers, as: H
  alias PlausibleWeb.MCP.{RateLimit, Tools}
  alias PlausibleWeb.Plugs.AuthorizeOAuthAPI

  require Logger

  @resource ProtectedResources.mcp()

  @supported_versions ["2026-07-28"]
  @legacy_versions ["2025-11-25"]

  @public_methods ["server/discover"]

  plug :authorize when action == :handle

  defp authorize(conn, _opts) do
    case message(conn.body_params) do
      {:ok, _message, method, _id} when method in @public_methods ->
        conn

      :error ->
        conn

      {:ok, _message, "tools/call", id} ->
        conn
        |> AuthorizeOAuthAPI.call(resource: @resource)
        |> check_tool_call_rate_limit(id)

      _request_or_notification ->
        conn
        |> AuthorizeOAuthAPI.call(resource: @resource)
        |> check_burst_limit()
    end
  end

  # A tool error lets the model tell the user why the call failed.
  defp check_tool_call_rate_limit(%Plug.Conn{halted: true} = conn, _id), do: conn

  defp check_tool_call_rate_limit(conn, id) do
    case RateLimit.check_tool_call(conn.assigns.current_team) do
      :ok ->
        conn

      {:error, reason, message} ->
        Plausible.OpenTelemetry.add_error_attribute(reason)

        conn
        |> send_json(
          200,
          success_response(id, %{content: [text_content(message)], isError: true})
        )
        |> halt()
    end
  end

  defp check_burst_limit(%Plug.Conn{halted: true} = conn), do: conn

  defp check_burst_limit(conn) do
    case RateLimit.check_burst(conn.assigns.current_team) do
      :ok ->
        conn

      {:error, :rate_limit_burst} ->
        Plausible.OpenTelemetry.add_error_attribute(:rate_limit_burst)
        H.too_many_requests(conn, "too_many_requests")
    end
  end

  @cache_ttl_ms :timer.minutes(5)
  @cache_scope "public"

  @version_key "io.modelcontextprotocol/protocolVersion"
  @capabilities_key "io.modelcontextprotocol/clientCapabilities"
  @server_info_key "io.modelcontextprotocol/serverInfo"

  @doc """
  Answers a single JSON-RPC request (https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#sending-messages).
  """
  def handle(conn, _params) do
    case message(conn.body_params) do
      {:ok, message, method, id} ->
        if legacy?(conn, message) do
          handle_legacy_request(conn, message, method, id)
        else
          handle_request(conn, message, method, id)
        end

      {:notification, message} ->
        if legacy?(conn, message),
          do: handle_legacy_notification(conn),
          else: invalid_request(conn)

      :error ->
        invalid_request(conn)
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

  defp handle_request(conn, message, method, id) do
    meta = meta(message)

    with :ok <- validate_headers_present(conn, method),
         :ok <- validate_meta_fields(meta),
         :ok <- validate_header_body_match(conn, message, method, meta),
         :ok <- validate_version(meta[@version_key], @supported_versions) do
      send_dispatch(conn, dispatch(conn, id, method, message))
    else
      error -> send_error(conn, id, error)
    end
  end

  defp message(%{"jsonrpc" => "2.0", "method" => method, "id" => id} = message)
       when is_binary(method),
       do: {:ok, message, method, id}

  defp message(%{"jsonrpc" => "2.0", "method" => method} = message) when is_binary(method),
    do: {:notification, message}

  defp message(_body_params), do: :error

  @always_expected_headers ["mcp-protocol-version", "mcp-method"]
  defp validate_headers_present(conn, method) do
    expected_headers =
      if(expect_name_header?(method),
        do: ["mcp-name"],
        else: []
      )

    expected_headers = expected_headers ++ @always_expected_headers

    case Enum.filter(expected_headers, fn header -> conn |> get_header(header) |> is_nil() end) do
      [] ->
        :ok

      [first_missing_header | _] ->
        header_mismatch("Missing required header: #{first_missing_header}")
    end
  end

  defp validate_meta_fields(meta) do
    cond do
      not is_binary(meta[@version_key]) ->
        invalid_params("Missing or invalid _meta field: #{@version_key}")

      not is_map(meta[@capabilities_key]) ->
        invalid_params("Missing or invalid _meta field: #{@capabilities_key}")

      true ->
        :ok
    end
  end

  # The body is the source of truth. Headers must match the body.
  defp validate_header_body_match(conn, message, method, meta) do
    cond do
      get_header(conn, "mcp-protocol-version") != meta[@version_key] ->
        header_mismatch("Header mcp-protocol-version does not match _meta protocolVersion")

      get_header(conn, "mcp-method") != method ->
        header_mismatch("Header mcp-method does not match request method")

      expect_name_header?(method) and
          decode_header_value(get_header(conn, "mcp-name")) != params(message)["name"] ->
        header_mismatch("Header mcp-name does not match params.name")

      true ->
        :ok
    end
  end

  defp validate_version(version, supported) do
    if version in supported do
      :ok
    else
      {:error, 400, -32_022, "Unsupported protocol version",
       %{supported: supported, requested: version}}
    end
  end

  defp dispatch(_conn, id, "server/discover", _message) do
    {200, success_response(id, cacheable(discover_result()))}
  end

  defp dispatch(_conn, id, "tools/list", _message) do
    {200, success_response(id, cacheable(%{tools: Tools.list()}))}
  end

  defp dispatch(conn, id, "tools/call", message) do
    params = params(message)
    name = params["name"]

    case Tools.fetch(name) do
      {:ok, spec} ->
        Plausible.OpenTelemetry.add_tool_attribute(name)

        case Tools.call(conn, spec, params) do
          {:ok, value} ->
            {200, success_response(id, %{content: [text_content(value)], isError: false})}

          {:error, :insufficient_scope, scope} ->
            Plausible.OpenTelemetry.add_error_attribute(:insufficient_scope)

            {403, %{error: "insufficient_scope"},
             [{"www-authenticate", AuthorizeOAuthAPI.challenge(@resource, scope)}]}

          # Re-authorizing cannot fix these errors, so they stay tool errors
          # that the model can relay to the user.
          {:error, code, message} ->
            Plausible.OpenTelemetry.add_error_attribute(code)
            {200, success_response(id, %{content: [text_content(message)], isError: true})}
        end

      :error ->
        {400, error_response(id, -32_602, "Unknown tool")}
    end
  end

  defp dispatch(_conn, id, _method, _message) do
    {404, error_response(id, -32_601, "Method not found")}
  end

  defp cacheable(result) do
    Map.merge(result, %{ttlMs: @cache_ttl_ms, cacheScope: @cache_scope})
  end

  defp discover_result do
    %{
      supportedVersions: @supported_versions,
      capabilities: %{tools: %{}},
      instructions: instructions()
    }
  end

  defp instructions do
    "#{Plausible.product_name()} MCP server. Use list_sites to discover the sites the authorized team can access, then query_stats to query their analytics."
  end

  defp legacy?(conn, message) do
    get_header(conn, "mcp-protocol-version") not in @supported_versions and
      is_nil(meta(message)[@version_key])
  end

  defp handle_legacy_request(conn, message, "initialize" = method, id),
    do: send_dispatch(conn, legacy_dispatch(conn, id, method, message))

  defp handle_legacy_request(conn, message, method, id) do
    case validate_legacy_version(conn) do
      :ok -> send_dispatch(conn, legacy_dispatch(conn, id, method, message))
      error -> send_error(conn, id, error)
    end
  end

  defp handle_legacy_notification(conn) do
    case validate_legacy_version(conn) do
      :ok -> send_resp(conn, 202, "")
      error -> send_error(conn, nil, error)
    end
  end

  defp validate_legacy_version(conn) do
    case get_header(conn, "mcp-protocol-version") do
      nil -> header_mismatch("Missing required header: mcp-protocol-version")
      version -> validate_version(version, @supported_versions ++ @legacy_versions)
    end
  end

  defp legacy_dispatch(_conn, id, "initialize", message) do
    requested = params(message)["protocolVersion"]
    version = if requested in @legacy_versions, do: requested, else: hd(@legacy_versions)

    {200,
     success_response(id, %{
       protocolVersion: version,
       capabilities: %{tools: %{}},
       serverInfo: server_info(),
       instructions: instructions()
     })}
  end

  defp legacy_dispatch(_conn, id, "ping", _message),
    do: {200, %{jsonrpc: "2.0", id: id, result: %{}}}

  # Legacy clients treat any non-2xx status as a transport error, so JSON-RPC errors go out with 200.
  defp legacy_dispatch(conn, id, method, message) do
    case dispatch(conn, id, method, message) do
      {_status, %{error: %{}} = body} -> {200, body}
      other -> other
    end
  end

  defp success_response(id, result) do
    result = Map.merge(result, %{resultType: "complete", _meta: server_meta()})

    %{jsonrpc: "2.0", id: id, result: result}
  end

  defp server_meta, do: %{@server_info_key => server_info()}

  defp server_info, do: %{name: Plausible.product_name(), version: app_version()}

  defp error_response(id, code, message, data \\ nil) do
    error = %{code: code, message: message}
    error = if data, do: Map.put(error, :data, data), else: error
    %{jsonrpc: "2.0", id: id, error: error}
  end

  defp header_mismatch(message), do: {:error, 400, -32_020, message, nil}
  defp invalid_params(message), do: {:error, 400, -32_602, message, nil}

  defp text_content(value) when is_binary(value), do: %{type: "text", text: value}
  defp text_content(value), do: %{type: "text", text: JSON.encode!(value)}

  # `params` and `_meta` are client-supplied and need not be objects. `get_in/2`
  # raises on a scalar or a list, so neither is ever indexed into directly.
  defp params(%{"params" => params}) when is_map(params), do: params
  defp params(_message), do: %{}

  defp meta(message) do
    case params(message) do
      %{"_meta" => meta} when is_map(meta) -> meta
      _ -> %{}
    end
  end

  defp get_header(conn, name), do: conn |> get_req_header(name) |> List.first()

  defp expect_name_header?("tools/call" = _method), do: true
  defp expect_name_header?(_method), do: false

  # `Mcp-Name` arrives as `=?base64?<encoded>?=` when the value isn't header-safe,
  # so decode it before comparing against the body.
  defp decode_header_value("=?base64?" <> rest = value) do
    with [encoded, ""] <- String.split(rest, "?=", parts: 2),
         {:ok, decoded} <- Base.decode64(encoded) do
      decoded
    else
      _ -> value
    end
  end

  defp decode_header_value(value), do: value

  defp invalid_request(conn) do
    send_json(conn, 400, error_response(nil, -32_600, "Invalid Request"))
  end

  defp send_error(conn, id, {:error, status, code, message, data}),
    do: send_json(conn, status, error_response(id, code, message, data))

  defp send_dispatch(conn, {status, body}), do: send_json(conn, status, body)

  defp send_dispatch(conn, {status, body, headers}),
    do: conn |> merge_resp_headers(headers) |> send_json(status, body)

  defp send_json(conn, status, body) do
    conn
    |> put_status(status)
    |> json(body)
  end

  defp app_version do
    runtime_version() || to_string(Application.spec(:plausible, :vsn) || "0.0.0")
  end

  defp runtime_version do
    :plausible
    |> Application.get_env(:runtime_metadata, [])
    |> Keyword.get(:version)
  end
end
