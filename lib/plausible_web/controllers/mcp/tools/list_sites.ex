defmodule PlausibleWeb.MCP.Tools.ListSites do
  @moduledoc false
  @behaviour PlausibleWeb.MCP.Tool

  alias Plausible.Auth.Scopes
  alias Plausible.OAuth.ProtectedResources
  alias Plausible.Teams.Membership

  @definition %{
    name: "list_sites",
    title: "List sites",
    description:
      "List the sites (websites) the authorized team has access to. Returns each site's domain and timezone.",
    inputSchema: %{type: "object", properties: %{}, additionalProperties: false},
    annotations: %{readOnlyHint: true, openWorldHint: false, destructiveHint: false}
  }

  @access_requirements %{
    scope: ProtectedResources.scope!(ProtectedResources.mcp(), Scopes.sites_read()),
    roles: Membership.roles!([:owner, :admin, :editor, :billing, :viewer]),
    can_be_used_with_locked_team?: true
  }

  @impl true
  def definition, do: @definition

  @impl true
  def access_requirements, do: @access_requirements

  @impl true
  def call(conn, _arguments) do
    %{user: user, team: team} = conn.assigns.credential_context

    sites =
      user
      |> Plausible.Sites.list_for_team_member(team)
      |> Enum.map(&Map.take(&1, [:domain, :timezone]))

    {:ok, %{sites: sites}}
  end
end
