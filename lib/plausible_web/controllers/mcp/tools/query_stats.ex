defmodule PlausibleWeb.MCP.Tools.QueryStats do
  @moduledoc false

  use PlausibleWeb.MCP.Tool,
    operation: Plausible.Operation.QueryStats,
    site_scoped?: true
end
