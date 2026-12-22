defmodule Plausible.Operation.ListSites do
  @moduledoc """
  Lists the sites that the user can access, a page at a time.
  """

  alias Plausible.Auth.{CredentialContext, Scopes}
  alias Plausible.Pagination
  alias Plausible.Sites

  use Plausible.Operation,
    name: "list_sites",
    title: "List sites",
    description:
      "List the sites (websites) you have access to. Returns each site's domain and timezone. " <>
        "The list is paginated: to get the next page, pass `meta.after` from the result as `after`.",
    scope: Scopes.sites_read(),
    input_schema_path: "priv/json-schemas/list-sites-schema.json"

  @pagination_opts [cursor_fields: [{:id, :desc}], limit: 100, maximum_limit: 1000]

  @impl true
  def authorize(credential_context) do
    CredentialContext.require_scope(credential_context, scope())
  end

  @impl true
  def execute(%CredentialContext{user: user, team: team}, input, _opts) do
    page =
      user
      |> Sites.for_user_query(team)
      |> Pagination.paginate(input, @pagination_opts)

    {:ok,
     %{
       sites: Enum.map(page.entries, &Map.take(&1, [:domain, :timezone])),
       meta: Map.take(page.metadata, [:after, :before, :limit])
     }}
  end
end
