defmodule PlausibleWeb.MCP.Tools.QueryStats do
  @moduledoc false
  @behaviour PlausibleWeb.MCP.Tool

  use Plausible.Repo

  import Plug.Conn, only: [assign: 3]
  import PlausibleWeb.ControllerHelpers, only: [debug_metadata: 1]

  alias Plausible.Auth.Scopes
  alias Plausible.OAuth.ProtectedResources
  alias Plausible.Stats.{Query, QueryError}
  alias Plausible.Stats.JSONSchema.Utils
  alias Plausible.Teams.Membership

  @definition %{
    name: "query_stats",
    title: "Query stats",
    description:
      "Query a site's analytics. Accepts the same query as the #{Plausible.product_name()} Stats API v2 " <>
        "(POST /api/v2/query): `site_id` is a domain from list_sites. Returns the results, " <>
        "along with the query as it was interpreted.",
    inputSchema: Utils.to_draft_2020_12(Plausible.Stats.JSONSchema.raw_schema()),
    annotations: %{readOnlyHint: true}
  }

  @access_requirements %{
    scope: ProtectedResources.scope!(ProtectedResources.mcp(), Scopes.stats_read()),
    roles: Membership.roles!([:owner, :admin, :editor, :billing, :viewer])
  }

  @impl true
  def definition, do: @definition

  @impl true
  def access_requirements, do: @access_requirements

  @impl true
  def call(conn, arguments) do
    with :ok <- validate_arguments(arguments),
         {:ok, site} <- find_site(conn, arguments["site_id"]) do
      conn |> assign(:site, site) |> query(site, arguments)
    else
      {:error, code, message} -> {:error, code, message, conn}
    end
  end

  defp query(conn, site, arguments) do
    case Query.parse_and_build(site, arguments,
           debug_metadata: debug_metadata(conn),
           now: conn.private[:now]
         ) do
      # `QueryResult` only implements `Jason.Encoder`, so it is encoded here
      # rather than by `text_content/1`.
      {:ok, query} -> {:ok, site |> Plausible.Stats.query(query) |> Jason.encode!(), conn}
      {:error, %QueryError{code: code, message: message}} -> {:error, code, message, conn}
    end
  end

  defp validate_arguments(arguments) when is_map(arguments), do: :ok

  defp validate_arguments(_arguments),
    do: {:error, :failed_schema_validation, "Tool arguments must be an object"}

  # Looks the site up within the grant's team only, the same set list_sites returns.
  defp find_site(conn, domain) when is_binary(domain) do
    case Plausible.Sites.get_for_team_member(
           conn.assigns.current_user,
           conn.assigns.current_team,
           domain
         ) do
      nil ->
        {:error, :site_not_found,
         "Site #{domain} not found. Use list_sites to see the sites you can query."}

      site ->
        Plausible.OpenTelemetry.add_site_attributes(site)
        {:ok, Repo.preload(site, [:owners, :completed_imports])}
    end
  end

  defp find_site(_conn, _domain) do
    {:error, :missing_site_id, "Missing site_id. Use list_sites to see the sites you can query."}
  end
end
