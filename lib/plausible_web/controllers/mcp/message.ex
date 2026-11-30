defmodule PlausibleWeb.MCP.Message do
  @moduledoc """
  A JSON-RPC 2.0 message: a request (with an `id`) or a notification (without).
  """

  defmodule Request do
    @moduledoc false
    defstruct [:id, :method, :params, :meta]
  end

  defmodule Notification do
    @moduledoc false
    defstruct [:method, :params, :meta]
  end

  def parse(%{"jsonrpc" => "2.0", "method" => method, "id" => id} = body)
      when is_binary(method) do
    params = params(body)
    {:ok, %Request{id: id, method: method, params: params, meta: meta(params)}}
  end

  def parse(%{"jsonrpc" => "2.0", "method" => method} = body) when is_binary(method) do
    params = params(body)
    {:ok, %Notification{method: method, params: params, meta: meta(params)}}
  end

  def parse(_body), do: {:error, :invalid_message}

  defp params(%{"params" => params}) when is_map(params), do: params
  defp params(_body), do: %{}

  defp meta(%{"_meta" => meta}) when is_map(meta), do: meta
  defp meta(_params), do: %{}
end
