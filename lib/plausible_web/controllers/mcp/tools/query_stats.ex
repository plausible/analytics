defmodule PlausibleWeb.MCP.Tools.QueryStats do
  @moduledoc false

  use PlausibleWeb.MCP.OperationTool,
    operation: Plausible.Stats.Operations.QueryStats,
    title: "Query stats",
    description:
      "Query a site's analytics. Accepts the same query as the #{Plausible.product_name()} Stats API v2 " <>
        "(POST /api/v2/query, see https://plausible.io/docs/stats-api): `site_id` is a domain from list_sites. " <>
        "Returns the results, along with the query as it was interpreted."
end
