defmodule PlausibleWeb.MCP.Tool do
  @moduledoc """
  The behaviour of a single MCP tool. See `PlausibleWeb.MCP.Tools` for a
  list of all tools.
  """

  @callback spec() :: %{
              required(:name) => String.t(),
              required(:description) => String.t(),
              required(:inputSchema) => map(),
              required(:scope) => String.t(),
              required(:roles) => [atom()],
              optional(:can_be_used_with_locked_team?) => boolean()
            }

  @callback call(Plug.Conn.t(), tool_args :: map()) ::
              {:ok, term()} | {:error, atom(), String.t()}

  @public_fields [:name, :description, :inputSchema]

  def public_spec(tool), do: Map.take(tool.spec(), @public_fields)
end
