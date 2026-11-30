defmodule PlausibleWeb.MCP.MCPController do
  @moduledoc """
  Model Context Protocol (MCP) endpoint over Streamable HTTP, implementing the
  stateless `2026-07-28` revision of the protocol. Clients on `2025-11-25`
  are served without sessions.
  """

  use PlausibleWeb, :controller

  alias Plausible.OAuth.ProtectedResources
  alias PlausibleWeb.Api.Helpers, as: H
  alias PlausibleWeb.MCP.{Message, RateLimit, Response, Tools}
  alias PlausibleWeb.MCP.Message.{Notification, Request}
  alias PlausibleWeb.Plugs.AuthorizeOAuthAPI

  require Logger

  @resource ProtectedResources.mcp()

  @supported_versions ["2026-07-28"]
  @legacy_versions ["2025-11-25"]

  @public_methods ["server/discover"]

  plug :authorize when action == :handle

  defp authorize(conn, _opts) do
    case Message.parse(conn.body_params) do
      {:ok, %Request{method: method}} when method in @public_methods ->
        conn

      {:error, :invalid_message} ->
        conn

      {:ok, %Request{method: "tools/call", id: id}} ->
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
          success_response_body(id, %{content: [text_content(message)], isError: true})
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
    response =
      case Message.parse(conn.body_params) do
        {:ok, message} ->
          if legacy?(conn, message),
            do: handle_legacy_message(conn, message),
            else: handle_message(conn, message)

        {:error, :invalid_message} ->
          invalid_request()
      end

    send_response(conn, response)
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

  defp handle_message(conn, %Request{} = request) do
    with :ok <- validate_headers_present(conn, request.method),
         :ok <- validate_meta_fields(request.meta),
         :ok <- validate_header_body_match(conn, request),
         :ok <- validate_version(request.meta[@version_key], @supported_versions) do
      dispatch(conn, request)
    else
      error -> error_response(request.id, error)
    end
  end

  defp handle_message(_conn, %Notification{}), do: invalid_request()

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
  defp validate_header_body_match(conn, request) do
    cond do
      get_header(conn, "mcp-protocol-version") != request.meta[@version_key] ->
        header_mismatch("Header mcp-protocol-version does not match _meta protocolVersion")

      get_header(conn, "mcp-method") != request.method ->
        header_mismatch("Header mcp-method does not match request method")

      expect_name_header?(request.method) and
          decode_header_value(get_header(conn, "mcp-name")) != request.params["name"] ->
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

  defp dispatch(_conn, %Request{method: "server/discover", id: id}) do
    %Response{status: 200, body: success_response_body(id, cacheable(discover_result()))}
  end

  defp dispatch(_conn, %Request{method: "tools/list", id: id}) do
    %Response{status: 200, body: success_response_body(id, cacheable(%{tools: Tools.list()}))}
  end

  defp dispatch(conn, %Request{method: "tools/call", id: id, params: params}) do
    name = params["name"]

    case Tools.fetch(name) do
      {:ok, spec} ->
        Plausible.OpenTelemetry.add_tool_attribute(name)

        case Tools.call(conn, spec, params) do
          {:ok, value} ->
            %Response{
              status: 200,
              body: success_response_body(id, %{content: [text_content(value)], isError: false})
            }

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

            %Response{
              status: 200,
              body: success_response_body(id, %{content: [text_content(message)], isError: true})
            }
        end

      :error ->
        %Response{status: 400, body: error_response_body(id, -32_602, "Unknown tool")}
    end
  end

  defp dispatch(_conn, %Request{id: id}) do
    %Response{status: 404, body: error_response_body(id, -32_601, "Method not found")}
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
      error -> error_response(request.id, error)
    end
  end

  defp handle_legacy_message(conn, %Notification{}) do
    case validate_legacy_version(conn) do
      :ok -> %Response{status: 202}
      error -> error_response(nil, error)
    end
  end

  defp validate_legacy_version(conn) do
    case get_header(conn, "mcp-protocol-version") do
      nil -> header_mismatch("Missing required header: mcp-protocol-version")
      version -> validate_version(version, @supported_versions ++ @legacy_versions)
    end
  end

  defp legacy_dispatch(_conn, %Request{method: "initialize", id: id, params: params}) do
    requested = params["protocolVersion"]
    version = if requested in @legacy_versions, do: requested, else: hd(@legacy_versions)

    %Response{
      status: 200,
      body:
        success_response_body(id, %{
          protocolVersion: version,
          capabilities: %{tools: %{}},
          serverInfo: server_info(),
          instructions: instructions()
        })
    }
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

  defp success_response_body(id, result) do
    result = Map.merge(result, %{resultType: "complete", _meta: server_meta()})

    %{jsonrpc: "2.0", id: id, result: result}
  end

  defp server_meta, do: %{@server_info_key => server_info()}

  defp server_info, do: %{name: Plausible.product_name(), version: app_version()}

  defp error_response_body(id, code, message, data \\ nil) do
    error = %{code: code, message: message}
    error = if data, do: Map.put(error, :data, data), else: error
    %{jsonrpc: "2.0", id: id, error: error}
  end

  defp header_mismatch(message), do: {:error, 400, -32_020, message, nil}
  defp invalid_params(message), do: {:error, 400, -32_602, message, nil}

  defp text_content(value) when is_binary(value), do: %{type: "text", text: value}
  defp text_content(value), do: %{type: "text", text: JSON.encode!(value)}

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

  defp invalid_request,
    do: %Response{status: 400, body: error_response_body(nil, -32_600, "Invalid Request")}

  defp error_response(id, {:error, status, code, message, data}),
    do: %Response{status: status, body: error_response_body(id, code, message, data)}

  defp send_response(conn, %Response{body: nil} = response),
    do: conn |> merge_resp_headers(response.headers) |> send_resp(response.status, "")

  defp send_response(conn, %Response{} = response),
    do: conn |> merge_resp_headers(response.headers) |> send_json(response.status, response.body)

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
