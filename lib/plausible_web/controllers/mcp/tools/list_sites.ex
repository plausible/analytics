defmodule PlausibleWeb.MCP.Tools.ListSites do
  @moduledoc false
  @behaviour PlausibleWeb.MCP.Tool

  alias Plausible.Auth.Scopes
  alias Plausible.OAuth.ProtectedResources
  alias Plausible.Teams.Membership

  @tool_spec %{
    name: "list_sites",
    scope: ProtectedResources.scope!(ProtectedResources.mcp(), Scopes.sites_read()),
    roles: Membership.roles!([:owner, :admin, :editor, :billing, :viewer]),
    can_be_used_with_locked_team?: true,
    description:
      "List the sites (websites) the authorized team has access to. Returns each site's domain and timezone.",
    inputSchema: %{type: "object", properties: %{}, additionalProperties: false}
  }

  @impl true
  def spec, do: @tool_spec

  @impl true
  def call(conn, _tool_args) do
    sites =
      conn.assigns.current_user
      |> Plausible.Sites.list_for_team_member(conn.assigns.current_team)
      |> Enum.map(&Map.take(&1, [:domain, :timezone]))

    {:ok, %{sites: sites}}
  end
end
