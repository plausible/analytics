defmodule Plausible.Sites.Operations.ListSites do
  @moduledoc """
  The sites the caller can access, in the credential's team if it has one.
  """

  alias Plausible.Teams.Membership

  use Plausible.Operation,
    name: "list_sites",
    scope: Plausible.Auth.Scopes.sites_read(),
    site_scoped?: false,
    roles: [
      team: Membership.roles!([:owner, :admin, :editor, :viewer, :billing]),
      guest: [:editor, :viewer]
    ],
    input_schema: %{
      type: "object",
      properties: %{
        team_id: %{type: "string", description: "For API keys without a team."},
        after: %{type: "string", description: "Cursor for the next page."},
        before: %{type: "string", description: "Cursor for the previous page."},
        limit: %{type: "integer", minimum: 1, maximum: 1000}
      },
      additionalProperties: false
    },
    # OAuth grants are scoped to a team, so MCP takes no `team_id`.
    mcp_input_schema: %{
      type: "object",
      properties: %{
        after: %{type: "string", description: "Cursor for the next page."},
        before: %{type: "string", description: "Cursor for the previous page."},
        limit: %{type: "integer", minimum: 1, maximum: 1000}
      },
      additionalProperties: false
    }

  @pagination_opts [cursor_fields: [{:id, :desc}], limit: 100, maximum_limit: 1000]

  @impl Plausible.Operation
  def call(context, input) do
    team = context.team || Plausible.Teams.get(input["team_id"])

    page =
      context.user
      |> Plausible.Sites.for_user_query(team)
      |> Plausible.Pagination.paginate(input, @pagination_opts)

    {:ok,
     %{
       sites: Enum.map(page.entries, &Map.take(&1, [:domain, :timezone])),
       meta: Map.take(page.metadata, [:after, :before, :limit])
     }}
  end
end
