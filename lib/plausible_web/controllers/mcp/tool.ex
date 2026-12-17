defmodule PlausibleWeb.MCP.Tool do
  @moduledoc """
  The behaviour of a single MCP tool. See `PlausibleWeb.MCP.Tools` for a
  list of all tools.

  `definition/0` is the tool definition from the MCP spec, as `tools/list`
  serves it. `access_requirements/0` holds what the caller needs to use the
  tool. `PlausibleWeb.MCP.Tools` checks it before it calls `call/2`.

  A tool with `site_scoped?: true` takes a `site_id` argument. It runs only
  when the caller's team has that site, with the site in `conn.assigns.credential_context.site`.
  """

  @callback definition() :: %{
              required(:name) => String.t(),
              required(:title) => String.t(),
              required(:description) => String.t(),
              required(:inputSchema) => map(),
              required(:annotations) => %{
                required(:readOnlyHint) => boolean(),
                required(:openWorldHint) => boolean(),
                required(:destructiveHint) => boolean()
              }
            }

  @callback access_requirements() :: %{
              required(:scope) => String.t(),
              required(:roles) => [atom()],
              optional(:can_be_used_with_locked_team?) => boolean(),
              optional(:site_scoped?) => boolean()
            }

  @callback call(Plug.Conn.t(), arguments :: map() | nil) ::
              {:ok, term()} | {:error, atom(), String.t()}
end
