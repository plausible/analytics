defmodule PlausibleWeb.MCP.Tools.ListSites do
  @moduledoc false
  @behaviour PlausibleWeb.MCP.Tool

  alias Plausible.Auth.Scopes
  alias Plausible.OAuth.ProtectedResources
  alias Plausible.Operation
  alias Plausible.Operation.{InputSchemaError, ListSites}
  alias Plausible.Stats.JSONSchema.Utils

  @definition %{
    name: ListSites.name(),
    title: ListSites.title(),
    description: ListSites.description(),
    inputSchema: Utils.to_draft_2020_12(ListSites.input_schema()),
    annotations: %{readOnlyHint: true}
  }

  @access_requirements %{
    scope: ProtectedResources.scope!(ProtectedResources.mcp(), Scopes.sites_read())
  }

  @impl true
  def definition, do: @definition

  @impl true
  def access_requirements, do: @access_requirements

  @impl true
  def call(conn, arguments) do
    context = %Operation.Context{
      user: conn.assigns.current_user,
      team: conn.assigns.current_team
    }

    case Operation.run(ListSites, context, arguments) do
      {:ok, result} ->
        {:ok, result}

      {:error, :team_not_found} ->
        {:error, :team_not_found, "You are not a member of this team."}

      {:error, %InputSchemaError{code: code, message: message}} ->
        {:error, code, message}
    end
  end
end
