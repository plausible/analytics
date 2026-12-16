defmodule PlausibleWeb.MCP.Tool do
  @moduledoc """
  The behaviour of a single MCP tool. See `PlausibleWeb.MCP.Tools` for a
  list of all tools.

  `definition/0` is the tool definition from the MCP spec, as `tools/list`
  serves it. `access_requirements/0` holds the OAuth scope that the grant needs.
  `PlausibleWeb.MCP.Tools` checks it before it calls `call/2`. All other access
  rules belong to the `Plausible.Operation` that the tool runs.

  A tool with `site_scoped?: true` takes a `site_id` argument. If the caller's
  team has that site, the site is in `conn.assigns.site`.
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
              optional(:site_scoped?) => boolean()
            }

  @callback call(Plug.Conn.t(), arguments :: map()) ::
              {:ok, term()} | {:error, atom(), String.t()}
end
