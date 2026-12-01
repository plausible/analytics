defmodule PlausibleWeb.MCP.Tool do
  @moduledoc """
  The behaviour of a single MCP tool. See `PlausibleWeb.MCP.Tools` for a
  list of all tools.

  `definition/0` is the tool definition from the MCP spec, as `tools/list`
  serves it. `access_requirements/0` holds what the caller needs to use the
  tool. `PlausibleWeb.MCP.Tools` checks it before it calls `call/2`.
  """

  @callback definition() :: %{
              required(:name) => String.t(),
              required(:title) => String.t(),
              required(:description) => String.t(),
              required(:inputSchema) => map(),
              required(:annotations) =>
                %{required(:readOnlyHint) => true}
                | %{required(:destructiveHint) => true, optional(atom()) => term()}
            }

  @callback access_requirements() :: %{
              required(:scope) => String.t(),
              required(:roles) => [atom()],
              optional(:can_be_used_with_locked_team?) => boolean()
            }

  @callback call(conn :: Plug.Conn.t(), arguments :: term()) ::
              {:ok, value :: term(), conn :: Plug.Conn.t()}
              | {:error, code :: atom(), message :: String.t(), conn :: Plug.Conn.t()}
end
