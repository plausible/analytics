defmodule Plausible.Operation.ListSites do
  @moduledoc """
  Lists the sites of the context's team, a page at a time.
  """

  use Plausible.Operation, input_schema: "priv/json-schemas/list-sites-schema.json"

  alias Plausible.Auth.{CredentialContext, Scopes}
  alias Plausible.{Pagination, Sites}
  alias Plausible.Teams.Membership

  @pagination_opts [cursor_fields: [{:id, :desc}], limit: 100, maximum_limit: 1000]

  @impl true
  def scope, do: Scopes.sites_read()

  @impl true
  def site_opts, do: nil

  # Works for locked teams too.
  @impl true
  def authorize(credential_context) do
    with :ok <- CredentialContext.require_scope(credential_context, scope()) do
      CredentialContext.require_team_role(
        credential_context,
        Membership.roles!([:owner, :admin, :editor, :billing, :viewer])
      )
    end
  end

  @impl true
  def execute(%CredentialContext{team: team}, input, _opts) do
    with :ok <- validate_input(input) do
      {:ok, team |> Sites.for_team_query() |> page(input)}
    end
  end

  @doc false
  # Shared with `Plausible.Operation.LegacyListSites`.
  def page(query, input) do
    page = Pagination.paginate(query, input, @pagination_opts)

    %{
      sites: Enum.map(page.entries, &Map.take(&1, [:domain, :timezone])),
      meta: Map.take(page.metadata, [:after, :before, :limit])
    }
  end
end
