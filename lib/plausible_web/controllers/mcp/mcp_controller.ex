defmodule PlausibleWeb.MCP.MCPController do
  @moduledoc """
  Model Context Protocol (MCP) endpoint over Streamable HTTP, implementing the
  stateless `2026-07-28` revision of the protocol. Clients on `2025-11-25`
  are served without sessions.
  """

  use PlausibleWeb, :controller

  alias Plausible.OAuth.ProtectedResources
  alias PlausibleWeb.MCP.{Message, Protocol, RateLimit, Response, Tools}
  alias PlausibleWeb.MCP.Message.{Notification, Request}
  alias PlausibleWeb.Plugs.AuthorizeOAuthAPI

  require Logger

  @resource ProtectedResources.mcp()

  @supported_versions ["2026-07-28"]
  @legacy_versions ["2025-11-25"]

  @public_methods ["server/discover"]

  @cache_ttl_ms :timer.minutes(5)
  @cache_scope "public"

  @version_key "io.modelcontextprotocol/protocolVersion"
  @capabilities_key "io.modelcontextprotocol/clientCapabilities"

  @doc """
  Answers a single JSON-RPC request (https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#sending-messages).
  """
  def handle(conn, _params) do
    with {:ok, message} <- Message.parse(conn.body_params),
         {:ok, conn} <- authorize_and_rate_limit(conn, message) do
      response =
        if legacy?(conn, message),
          do: handle_legacy_message(conn, message),
          else: handle_message(conn, message)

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

  defp authorize_and_rate_limit(conn, %Request{method: method}) when method in @public_methods,
    do: {:ok, conn}

  defp authorize_and_rate_limit(conn, message) do
    case AuthorizeOAuthAPI.call(conn, resource: @resource) do
      %Plug.Conn{halted: true} = conn -> {:halted, conn}
      conn -> check_rate_limit(conn, message)
    end
  end

  # A tool error lets the model tell the user why the call failed.
  defp check_rate_limit(conn, %Request{method: "tools/call", id: id}) do
    case RateLimit.check_tool_call(conn.assigns.current_team) do
      :ok ->
        {:ok, conn}

      {:error, reason, message} ->
        Plausible.OpenTelemetry.add_error_attribute(reason)

        {:error,
         Protocol.success_response(id, %{
           content: [Protocol.text_content(message)],
           isError: true
         })}
    end
  end

  defp check_rate_limit(conn, _request_or_notification) do
    case RateLimit.check_burst(conn.assigns.current_team) do
      :ok ->
        {:ok, conn}

      {:error, :rate_limit_burst} ->
        Plausible.OpenTelemetry.add_error_attribute(:rate_limit_burst)
        {:error, %Response{status: 429, body: %{error: "too_many_requests"}}}
    end
  end

  defp handle_message(conn, %Request{} = request) do
    with :ok <- validate_headers_present(conn, request.method),
         :ok <- validate_meta_fields(request.meta),
         :ok <- validate_header_body_match(conn, request),
         :ok <- validate_version(request.meta[@version_key], @supported_versions) do
      dispatch(conn, request)
    else
      {:error, error} -> Protocol.error_response(request.id, error)
    end
  end

  defp handle_message(_conn, %Notification{}),
    do: Protocol.error_response(nil, Protocol.invalid_request())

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
        {:error, Protocol.header_mismatch("Missing required header: #{first_missing_header}")}
    end
  end

  defp validate_meta_fields(meta) do
    cond do
      not is_binary(meta[@version_key]) ->
        {:error, Protocol.invalid_params("Missing or invalid _meta field: #{@version_key}")}

      not is_map(meta[@capabilities_key]) ->
        {:error, Protocol.invalid_params("Missing or invalid _meta field: #{@capabilities_key}")}

      true ->
        :ok
    end
  end

  # The body is the source of truth. Headers must match the body.
  defp validate_header_body_match(conn, request) do
    cond do
      get_header(conn, "mcp-protocol-version") != request.meta[@version_key] ->
        {:error,
         Protocol.header_mismatch(
           "Header mcp-protocol-version does not match _meta protocolVersion"
         )}

      get_header(conn, "mcp-method") != request.method ->
        {:error, Protocol.header_mismatch("Header mcp-method does not match request method")}

      expect_name_header?(request.method) and
          decode_header_value(get_header(conn, "mcp-name")) != request.params["name"] ->
        {:error, Protocol.header_mismatch("Header mcp-name does not match params.name")}

      true ->
        :ok
    end
  end

  defp validate_version(version, supported) do
    if version in supported do
      :ok
    else
      {:error, Protocol.unsupported_version(supported, version)}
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
      {:ok, spec} ->
        Plausible.OpenTelemetry.add_tool_attribute(name)

        case Tools.call(conn, spec, params) do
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
              headers: [{"www-authenticate", AuthorizeOAuthAPI.challenge(@resource, scope)}]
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
      is_nil(message.meta[@version_key])
  end

  defp handle_legacy_message(conn, %Request{method: "initialize"} = request),
    do: legacy_dispatch(conn, request)

  defp handle_legacy_message(conn, %Request{} = request) do
    case validate_legacy_version(conn) do
      :ok -> legacy_dispatch(conn, request)
      {:error, error} -> Protocol.error_response(request.id, error)
    end
  end

  defp handle_legacy_message(conn, %Notification{}) do
    case validate_legacy_version(conn) do
      :ok -> %Response{status: 202}
      {:error, error} -> Protocol.error_response(nil, error)
    end
  end

  defp validate_legacy_version(conn) do
    case get_header(conn, "mcp-protocol-version") do
      nil -> {:error, Protocol.header_mismatch("Missing required header: mcp-protocol-version")}
      version -> validate_version(version, @supported_versions ++ @legacy_versions)
    end
  end

  defp legacy_dispatch(_conn, %Request{method: "initialize", id: id, params: params}) do
    requested = params["protocolVersion"]
    version = if requested in @legacy_versions, do: requested, else: hd(@legacy_versions)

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

  defp send_response(conn, %Response{body: nil} = response),
    do: conn |> merge_resp_headers(response.headers) |> send_resp(response.status, "")

  defp send_response(conn, %Response{} = response),
    do: conn |> merge_resp_headers(response.headers) |> send_json(response.status, response.body)

  defp send_json(conn, status, body) do
    conn
    |> put_status(status)
    |> json(body)
  end
end
