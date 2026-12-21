defmodule Plausible.Operation.ListSites do
  @moduledoc """
  Lists the sites that the user can access, a page at a time.
  """

  use Plausible.Operation,
    name: "list_sites",
    title: "List sites",
    description:
      "List the sites (websites) you have access to. Returns each site's domain and timezone. " <>
        "The list is paginated: to get the next page, pass `meta.after` from the result as `after`.",
    input_schema: "priv/json-schemas/list-sites-schema.json"

  alias Plausible.Auth
  alias Plausible.Operation.Context
  alias Plausible.Pagination
  alias Plausible.Sites
  alias Plausible.Teams

  @pagination_opts [cursor_fields: [{:id, :desc}], limit: 100, maximum_limit: 1000]

  @impl true
  def authorize(%Context{team: nil}), do: :ok

  def authorize(%Context{team: team, user: user}) do
    if Auth.super_admin?(user) or Teams.Memberships.team_member?(team, user) do
      :ok
    else
      {:error, :team_not_found}
    end
  end

  @impl true
  def execute(%Context{user: user, team: team}, input) do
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
