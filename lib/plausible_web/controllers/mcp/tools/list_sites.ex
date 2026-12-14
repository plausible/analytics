defmodule PlausibleWeb.MCP.Tools.ListSites do
  @moduledoc false

  use PlausibleWeb.MCP.OperationTool,
    operation: Plausible.Sites.Operations.ListSites,
    title: "List sites",
    description:
      "List the sites (websites) the authorized team has access to. Returns each site's domain and timezone, " <>
        "100 at a time; pass `meta.after` as `after` for the next page."
end
