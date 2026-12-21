defmodule PlausibleWeb.MCP.Tool do
  @moduledoc """
  The behaviour of a single MCP tool. See `PlausibleWeb.MCP.Tools` for a
  list of all tools.

  `definition/0` is the tool definition from the MCP spec, as `tools/list`
  serves it. `PlausibleWeb.MCP.Tools` authorizes `operation/0`, a
  `Plausible.Operation`, before it calls `call/2`.

  When the operation takes a site and the caller's team has the one in the
  `site_id` argument, it is in `conn.assigns.credential_context.site`.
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

  @callback operation() :: module()

  @callback call(Plug.Conn.t(), arguments :: map()) ::
              {:ok, term()} | {:error, atom(), String.t()}
end
