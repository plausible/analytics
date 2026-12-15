defmodule Plausible.Stats.Operations.QueryStats do
  @moduledoc """
  Runs a Stats API v2 query.
  """

  use Plausible.Repo

  alias Plausible.Stats.{Query, QueryError}
  alias Plausible.Teams.Membership

  use Plausible.Operation,
    name: "query_stats",
    scope: Plausible.Auth.Scopes.stats_read(),
    site_scoped?: true,
    roles: [
      team: Membership.roles!([:owner, :admin, :editor, :viewer, :billing]),
      guest: [:editor, :viewer]
    ],
    input_schema: Plausible.Stats.JSONSchema.raw_schema()

  # `Query.parse_and_build/3` validates against the schema itself.
  @impl Plausible.Operation
  def validate_input(_input, _interface), do: :ok

  @impl Plausible.Operation
  def call(context, input) do
    site = Repo.preload(context.site, [:owners, :completed_imports])

    case Query.parse_and_build(site, input,
           debug_metadata: context.debug_metadata,
           now: context.now
         ) do
      {:ok, query} ->
        {:ok, Plausible.Stats.query(site, query)}

      {:error, %QueryError{code: code, message: message}} ->
        {:error, {:invalid_input, code, message}}
    end
  end
end
