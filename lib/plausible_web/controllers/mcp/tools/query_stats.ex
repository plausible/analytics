defmodule PlausibleWeb.MCP.Tools.QueryStats do
  @moduledoc false
  @behaviour PlausibleWeb.MCP.Tool

  use Plausible.Repo

  import PlausibleWeb.ControllerHelpers, only: [debug_metadata: 1]

  alias Plausible.Auth.Scopes
  alias Plausible.OAuth.ProtectedResources
  alias Plausible.Operation.{InputSchemaError, QueryStats}
  alias Plausible.Stats.{Query, QueryError}
  alias Plausible.Stats.JSONSchema.Utils
  alias Plausible.Teams.Membership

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

  @access_requirements %{
    scope: ProtectedResources.scope!(ProtectedResources.mcp(), Scopes.stats_read()),
    roles: Membership.roles!([:owner, :admin, :editor, :billing, :viewer]),
    site_scoped?: true
  }

  @impl true
  def definition, do: @definition

  @impl true
  def access_requirements, do: @access_requirements

  @impl true
  def call(conn, arguments) do
    site = Repo.preload(conn.assigns.credential_context.site, :completed_imports)

    with :ok <- QueryStats.validate_input(arguments),
         {:ok, query} <-
           Query.parse_and_build(site, arguments,
             debug_metadata: debug_metadata(conn),
             now: conn.private[:now]
           ) do
      # `QueryResult` only implements `Jason.Encoder`, so it is encoded here
      # rather than by `text_content/1`.
      {:ok, site |> Plausible.Stats.query(query) |> Jason.encode!()}
    else
      {:error, %error{code: code, message: message}}
      when error in [InputSchemaError, QueryError] ->
        {:error, code, message}
    end
  end
end
