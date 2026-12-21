defmodule PlausibleWeb.MCP.Tools.QueryStats do
  @moduledoc false
  @behaviour PlausibleWeb.MCP.Tool

  import PlausibleWeb.ControllerHelpers, only: [debug_metadata: 1]

  alias Plausible.Operation.QueryStats
  alias Plausible.Stats.JSONSchema.Utils

  @definition %{
    name: "query_stats",
    title: "Query stats",
    description:
      "Query a site's analytics. Accepts the same query as the #{Plausible.product_name()} Stats API v2 " <>
        "(POST /api/v2/query, see https://plausible.io/docs/stats-api): `site_id` is a domain from list_sites. " <>
        "Returns the results, along with the query as it was interpreted.",
    inputSchema: Utils.to_draft_2020_12(QueryStats.input_schema()),
    annotations: %{readOnlyHint: true}
  }

  @impl true
  def definition, do: @definition

  @impl true
  def operation, do: QueryStats

  @impl true
  def call(conn, arguments) do
    opts = [debug_metadata: debug_metadata(conn), now: conn.private[:now]]

    case QueryStats.execute(conn.assigns.credential_context, arguments, opts) do
      # The query result only implements `Jason.Encoder`, so it is encoded
      # here rather than by `text_content/1`.
      {:ok, result} -> {:ok, Jason.encode!(result)}
      error -> error
    end
  end
end
