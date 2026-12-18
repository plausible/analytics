defmodule Plausible.Operation.QueryStats do
  @moduledoc """
  Runs a Stats API v2 query on a site.
  """

  use Plausible
  use Plausible.Repo

  alias Plausible.Auth
  alias Plausible.Operation.Context
  alias Plausible.Stats
  alias Plausible.Stats.JSONSchema.Utils
  alias Plausible.Teams

  use Plausible.Operation,
    name: "query_stats",
    title: "Query stats",
    description:
      "Query a site's analytics. Accepts the same query as the #{Plausible.product_name()} Stats API v2 " <>
        "(POST /api/v2/query, see https://plausible.io/docs/stats-api): `site_id` is a domain from list_sites. " <>
        "Returns the results, along with the query as it was interpreted.",
    input_schema: "priv/json-schemas/query-api-schema.json",
    resolve_input_schema: fn raw_schema ->
      Utils.traverse(raw_schema, fn
        %{"$comment" => "only :ee"} = value ->
          if(ee?(), do: Map.delete(value, "$comment"), else: :remove)

        value ->
          value
      end)
    end

  @impl true
  def authorize(%Context{site: nil}), do: {:error, :site_not_found}

  def authorize(%Context{site: site, team: team, user: user}) do
    cond do
      Auth.super_admin?(user) -> :ok
      team && team.id != site.team_id -> {:error, :site_not_found}
      not Teams.Memberships.site_member?(site, user) -> {:error, :site_not_found}
      Teams.locked?(Repo.preload(site, :team).team) -> {:error, :site_locked}
      true -> :ok
    end
  end

  @impl true
  def execute(%Context{} = context, input) do
    site = Repo.preload(context.site, [:owners, :completed_imports])

    with {:ok, query} <-
           Stats.Query.parse_and_build(site, input,
             debug_metadata: context.debug_metadata,
             now: context.now
           ) do
      {:ok, Stats.query(site, query)}
    end
  end

  @impl true
  def format_input_schema_errors(errors, input) do
    Enum.map_join(errors, "\n", fn {error, path} ->
      value = JSONPointer.get!(input, path)

      "#{path}: #{reword(path, error, value)}"
    end)
  end

  @no_matches "Expected exactly one of the schemata to match, but none of them did."

  defp reword("#/dimensions/" <> _, @no_matches, value), do: "Invalid dimension #{i(value)}"
  defp reword("#/metrics/" <> _, @no_matches, value), do: "Invalid metric #{i(value)}"
  defp reword("#/filters/" <> _, @no_matches, value), do: "Invalid filter #{i(value)}"
  defp reword("#/date_range", @no_matches, value), do: "Invalid date range #{i(value)}"

  defp reword("#/order_by/" <> _, @no_matches, value) do
    "Invalid value in order_by #{i(value)}"
  end

  defp reword(_path, error, _value), do: error

  defp i(value), do: inspect(value, charlists: :as_lists)
end
