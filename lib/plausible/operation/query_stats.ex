defmodule Plausible.Operation.QueryStats do
  @moduledoc """
  Runs a Stats API v2 query on the context's site.
  """

  use Plausible.Operation, input_schema: "priv/json-schemas/query-api-schema.json"
  use Plausible.Repo

  alias Plausible.Auth.{CredentialContext, Scopes}
  alias Plausible.Stats
  alias Plausible.Stats.{Query, QueryError}
  alias Plausible.Teams.Membership

  @impl true
  def scope, do: Scopes.stats_read()

  @impl true
  def site_opts, do: [include_consolidated?: true]

  @impl true
  def authorize(credential_context) do
    with :ok <- CredentialContext.require_scope(credential_context, scope()),
         :ok <- CredentialContext.require_unlocked_team(credential_context),
         :ok <- CredentialContext.require_site(credential_context) do
      CredentialContext.require_site_role(
        credential_context,
        Membership.roles!([:owner, :admin, :editor, :billing, :viewer])
      )
    end
  end

  @doc """
  Takes `:debug_metadata` and `:now`.
  """
  @impl true
  def execute(%CredentialContext{site: site}, input, opts) do
    site
    |> Repo.preload(:completed_imports)
    |> query(input, opts)
  end

  @doc """
  Queries `site` without authorizing, for callers without a credential.
  """
  @spec query(Plausible.Site.t(), map(), keyword()) ::
          {:ok, term()} | {:error, atom(), String.t()}
  def query(site, input, opts) do
    with :ok <- validate_input(input) do
      case Query.parse_and_build(site, input, Keyword.take(opts, [:debug_metadata, :now])) do
        {:ok, query} -> {:ok, Stats.query(site, query)}
        {:error, %QueryError{code: code, message: message}} -> {:error, code, message}
      end
    end
  end

  def format_input_errors(errors, input) do
    Enum.map_join(errors, "\n", fn {error, path} ->
      "#{path}: #{reword(path, error, JSONPointer.get!(input, path))}"
    end)
  end

  @no_matches "Expected exactly one of the schemata to match, but none of them did."

  defp reword("#/dimensions/" <> _, @no_matches, value), do: "Invalid dimension #{i(value)}"
  defp reword("#/metrics/" <> _, @no_matches, value), do: "Invalid metric #{i(value)}"
  defp reword("#/filters/" <> _, @no_matches, value), do: "Invalid filter #{i(value)}"
  defp reword("#/date_range", @no_matches, value), do: "Invalid date range #{i(value)}"
  defp reword("#/order_by/" <> _, @no_matches, value), do: "Invalid value in order_by #{i(value)}"
  defp reword(_path, error, _value), do: error

  defp i(value), do: inspect(value, charlists: :as_lists)
end
