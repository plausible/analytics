defmodule PlausibleWeb.MCP.Protocol do
  @moduledoc """
  The rules and the wire format of the Model Context Protocol (MCP).
  """

  import Plug.Conn, only: [get_req_header: 2, put_resp_content_type: 2, resp: 3]

  alias PlausibleWeb.MCP.Message.Request

  defmodule Error do
    @moduledoc false
    defstruct [:status, :code, :message, data: nil]
  end

  @supported_versions ["2026-07-28"]
  @legacy_versions ["2025-11-25"]

  @version_key "io.modelcontextprotocol/protocolVersion"
  @capabilities_key "io.modelcontextprotocol/clientCapabilities"
  @server_info_key "io.modelcontextprotocol/serverInfo"

  def supported_versions, do: @supported_versions

  def legacy?(conn, message) do
    get_header(conn, "mcp-protocol-version") not in @supported_versions and
      is_nil(message.meta[@version_key])
  end

  def validate_request(conn, %Request{} = request) do
    with :ok <- validate_headers_present(conn, request.method),
         :ok <- validate_meta_fields(request.meta),
         :ok <- validate_header_body_match(conn, request) do
      validate_version(request.meta[@version_key], @supported_versions)
    end
  end

  def validate_legacy_request(conn) do
    case get_header(conn, "mcp-protocol-version") do
      nil -> {:error, header_mismatch("Missing required header: mcp-protocol-version")}
      version -> validate_version(version, @supported_versions ++ @legacy_versions)
    end
  end

  def legacy_version(requested) do
    if requested in @legacy_versions, do: requested, else: hd(@legacy_versions)
  end

  def success_response(conn, id, result),
    do: json_resp(conn, 200, success_response_body(id, result))

  def error_response(conn, id, %Error{} = error, legacy?) do
    status = if legacy?, do: 200, else: error.status
    json_resp(conn, status, error_response_body(id, error))
  end

  def json_resp(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> resp(status, Phoenix.json_library().encode_to_iodata!(body))
  end

  def invalid_request, do: %Error{status: 400, code: -32_600, message: "Invalid Request"}
  def method_not_found, do: %Error{status: 404, code: -32_601, message: "Method not found"}
  def unknown_tool, do: %Error{status: 400, code: -32_602, message: "Unknown tool"}
  def invalid_params(message), do: %Error{status: 400, code: -32_602, message: message}
  def header_mismatch(message), do: %Error{status: 400, code: -32_020, message: message}

  def unsupported_version(supported, requested) do
    %Error{
      status: 400,
      code: -32_022,
      message: "Unsupported protocol version",
      data: %{supported: supported, requested: requested}
    }
  end

  def text_content(value) when is_binary(value), do: %{type: "text", text: value}
  def text_content(value), do: %{type: "text", text: JSON.encode!(value)}

  def server_info, do: %{name: Plausible.product_name(), version: app_version()}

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
        {:error, header_mismatch("Missing required header: #{first_missing_header}")}
    end
  end

  defp validate_meta_fields(meta) do
    cond do
      not is_binary(meta[@version_key]) ->
        {:error, invalid_params("Missing or invalid _meta field: #{@version_key}")}

      not is_map(meta[@capabilities_key]) ->
        {:error, invalid_params("Missing or invalid _meta field: #{@capabilities_key}")}

      true ->
        :ok
    end
  end

  # The body is the source of truth. Headers must match the body.
  defp validate_header_body_match(conn, request) do
    cond do
      get_header(conn, "mcp-protocol-version") != request.meta[@version_key] ->
        {:error,
         header_mismatch("Header mcp-protocol-version does not match _meta protocolVersion")}

      get_header(conn, "mcp-method") != request.method ->
        {:error, header_mismatch("Header mcp-method does not match request method")}

      expect_name_header?(request.method) and
          decode_header_value(get_header(conn, "mcp-name")) != request.params["name"] ->
        {:error, header_mismatch("Header mcp-name does not match params.name")}

      true ->
        :ok
    end
  end

  defp validate_version(version, supported) do
    if version in supported do
      :ok
    else
      {:error, unsupported_version(supported, version)}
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

  defp success_response_body(id, result) do
    result = Map.merge(result, %{resultType: "complete", _meta: server_meta()})

    %{jsonrpc: "2.0", id: id, result: result}
  end

  defp error_response_body(id, %Error{} = error) do
    body = %{code: error.code, message: error.message}
    body = if error.data, do: Map.put(body, :data, error.data), else: body
    %{jsonrpc: "2.0", id: id, error: body}
  end

  defp server_meta, do: %{@server_info_key => server_info()}

  defp app_version do
    runtime_version() || to_string(Application.spec(:plausible, :vsn) || "0.0.0")
  end

  defp runtime_version do
    :plausible
    |> Application.get_env(:runtime_metadata, [])
    |> Keyword.get(:version)
  end
end
