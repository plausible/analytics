defmodule Plausible.Operation do
  @moduledoc """
  An operation shared by the REST API and the MCP server. Interfaces build the
  `Plausible.Operation.Context` and render the result; `run/3` does the rest.

      use Plausible.Operation,
        name: "get_site",
        scope: Scopes.sites_read(),
        site_scoped?: true,
        roles: [team: Membership.roles!([:owner, :admin]), guest: [:editor]],
        input_schema: %{type: "object", properties: %{...}},
        mcp_input_schema: %{type: "object", properties: %{...}}

  `scope` is the `Plausible.Auth.Scopes` scope that API keys and OAuth grants
  need. `roles` lists the team roles and, for guests, the guest roles on the site
  that may run the operation. `mcp_input_schema` defaults to `input_schema`.
  """

  alias Plausible.Operation.Context

  @type roles() :: [team: [atom()], guest: [atom()]]
  @type error() :: :site_not_found | :team_locked | {:invalid_input, atom(), String.t()}

  @callback name() :: String.t()
  @callback scope() :: String.t()
  @callback site_scoped?() :: boolean()
  @callback roles() :: roles()
  @callback input_schema() :: map()
  @callback mcp_input_schema() :: map()
  @callback validate_input(map(), Context.interface()) :: :ok | {:error, error()}
  @callback call(Context.t(), input :: map()) :: {:ok, term()} | {:error, term()}

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour Plausible.Operation

      @name Keyword.fetch!(opts, :name)
      @scope Keyword.fetch!(opts, :scope)
      @site_scoped? Keyword.fetch!(opts, :site_scoped?)
      @roles Keyword.fetch!(opts, :roles)
      @input_schema Keyword.fetch!(opts, :input_schema)
      @mcp_input_schema Keyword.get(opts, :mcp_input_schema, @input_schema)
      @resolved_input_schema Plausible.Operation.resolve_schema(@input_schema)
      @resolved_mcp_input_schema Plausible.Operation.resolve_schema(@mcp_input_schema)

      @impl Plausible.Operation
      def name, do: @name

      @impl Plausible.Operation
      def scope, do: @scope

      @impl Plausible.Operation
      def site_scoped?, do: @site_scoped?

      @impl Plausible.Operation
      def roles, do: @roles

      @impl Plausible.Operation
      def input_schema, do: @input_schema

      @impl Plausible.Operation
      def mcp_input_schema, do: @mcp_input_schema

      @impl Plausible.Operation
      def validate_input(input, :rest),
        do: Plausible.Operation.validate_input(@resolved_input_schema, input)

      def validate_input(input, :mcp),
        do: Plausible.Operation.validate_input(@resolved_mcp_input_schema, input)

      defoverridable validate_input: 2
    end
  end

  @doc """
  Runs `operation`. A caller without access to the site is told it is not
  found.
  """
  @spec run(module(), Context.t(), map()) :: {:ok, term()} | {:error, error() | term()}
  def run(operation, %Context{} = context, input) do
    with :ok <- operation.validate_input(input, context.interface),
         :ok <- authorize(operation, context) do
      operation.call(context, input)
    end
  end

  @spec has_role?(Context.t(), roles()) :: boolean()
  def has_role?(%Context{team_role: :guest, guest_role: guest_role}, roles),
    do: guest_role in Keyword.get(roles, :guest, [])

  def has_role?(%Context{team_role: team_role}, roles),
    do: team_role in Keyword.get(roles, :team, [])

  defp authorize(operation, context) do
    cond do
      not operation.site_scoped?() -> :ok
      is_nil(context.site) -> {:error, :site_not_found}
      context.super_admin? -> :ok
      context.team && context.team.id != context.site.team_id -> {:error, :site_not_found}
      not has_role?(context, operation.roles()) -> {:error, :site_not_found}
      Plausible.Teams.locked?(context.site.team) -> {:error, :team_locked}
      true -> :ok
    end
  end

  @doc false
  # Schemas are written with atom keys; the validator expects string keys.
  def resolve_schema(schema) do
    schema |> Jason.encode!() |> Jason.decode!() |> ExJsonSchema.Schema.resolve()
  end

  @doc false
  def validate_input(resolved_schema, input) do
    case ExJsonSchema.Validator.validate(resolved_schema, input) do
      :ok ->
        :ok

      {:error, errors} ->
        message = Enum.map_join(errors, "\n", fn {error, path} -> "#{path}: #{error}" end)
        {:error, {:invalid_input, :failed_schema_validation, message}}
    end
  end
end
