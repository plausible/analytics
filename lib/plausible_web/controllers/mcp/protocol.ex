defmodule PlausibleWeb.MCP.Protocol do
  @moduledoc """
  The rules and the wire format of the Model Context Protocol (MCP).
  """

  alias PlausibleWeb.MCP.Response

  defmodule Error do
    @moduledoc false
    defstruct [:status, :code, :message, data: nil]
  end

  @server_info_key "io.modelcontextprotocol/serverInfo"

  def success_response(id, result),
    do: %Response{status: 200, body: success_response_body(id, result)}

  def error_response(id, %Error{} = error),
    do: %Response{status: error.status, body: error_response_body(id, error)}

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
