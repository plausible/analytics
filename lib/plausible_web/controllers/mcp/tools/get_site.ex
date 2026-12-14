defmodule PlausibleWeb.MCP.Tools.GetSite do
  @moduledoc false

  use PlausibleWeb.MCP.OperationTool,
    operation: Plausible.Sites.Operations.GetSite,
    title: "Get site",
    description:
      "Get the details of a site: its domain, timezone, custom properties and tracker script configuration. " <>
        "`site_id` is a domain from list_sites. Returns the same result as the #{Plausible.product_name()} " <>
        "Sites API (GET /api/v1/sites/:site_id, see https://plausible.io/docs/sites-api)."
end
