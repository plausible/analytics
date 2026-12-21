defmodule Plausible.Operation.LegacyListSites do
  @moduledoc """
  Lists the user's sites in all teams, a page at a time, for a legacy API
  key without a team. Includes sites the user is a guest of.
  """

  use Plausible.Operation, input_schema: "priv/json-schemas/list-sites-schema.json"

  alias Plausible.Auth.{CredentialContext, Scopes}
  alias Plausible.Operation.ListSites
  alias Plausible.Sites
  alias Plausible.Teams.Membership

  @impl true
  def scope, do: Scopes.sites_read()

  @impl true
  def site_opts, do: nil

  # The role differs per site, so `execute/3` checks it in the query.
  @impl true
  def authorize(%CredentialContext{team: nil} = credential_context),
    do: CredentialContext.require_scope(credential_context, scope())

  @impl true
  def execute(%CredentialContext{user: user}, input, _opts) do
    with :ok <- validate_input(input) do
      roles = Membership.roles!([:owner, :admin, :editor, :billing, :viewer])
      {:ok, user |> Sites.for_user_query(roles) |> ListSites.page(input)}
    end
  end
end
