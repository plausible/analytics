defmodule PlausibleWeb.MCP.Tools.QueryStats do
  @moduledoc false
  @behaviour PlausibleWeb.MCP.Tool

  import PlausibleWeb.ControllerHelpers, only: [debug_metadata: 1]

  alias Plausible.Auth.Scopes
  alias Plausible.OAuth.ProtectedResources
  alias Plausible.Operation
  alias Plausible.Operation.{InputSchemaError, QueryStats}
  alias Plausible.Stats.JSONSchema.Utils
  alias Plausible.Stats.QueryError

  @definition %{
    name: QueryStats.name(),
    title: QueryStats.title(),
    description: QueryStats.description(),
    inputSchema: Utils.to_draft_2020_12(QueryStats.input_schema()),
    annotations: %{readOnlyHint: true}
  }

  @access_requirements %{
    scope: ProtectedResources.scope!(ProtectedResources.mcp(), Scopes.stats_read()),
    site_scoped?: true
  }

  @impl true
  def definition, do: @definition

  @impl true
  def access_requirements, do: @access_requirements

  @impl true
  def call(conn, arguments) do
    case Operation.run(QueryStats, context(conn), arguments) do
      # `QueryResult` only implements `Jason.Encoder`, so it is encoded here
      # rather than by `text_content/1`.
      {:ok, result} ->
        {:ok, Jason.encode!(result)}

      {:error, :site_not_found} ->
        site_not_found(arguments)

      {:error, :site_locked} ->
        {:error, :site_locked,
         "This team is locked due to missing active subscription. In order to use this tool, the team owner should subscribe to a suitable plan."}

      {:error, %InputSchemaError{code: code, message: message}} ->
        {:error, code, message}

      {:error, %QueryError{code: code, message: message}} ->
        {:error, code, message}
    end
  end

  defp context(%{assigns: %{site: site}} = conn) do
    %Operation.Context{
      user: conn.assigns.current_user,
      team: conn.assigns.current_team,
      site: site,
      now: conn.private[:now],
      debug_metadata: debug_metadata(conn)
    }
  end

  defp context(conn) do
    %Operation.Context{user: conn.assigns.current_user, team: conn.assigns.current_team}
  end

  defp site_not_found(%{"site_id" => domain}) when is_binary(domain) do
    {:error, :site_not_found,
     "Site #{domain} not found. Use list_sites to see the sites you can query."}
  end

  defp site_not_found(_arguments) do
    {:error, :missing_site_id, "Missing site_id. Use list_sites to see the sites you can query."}
  end
end
