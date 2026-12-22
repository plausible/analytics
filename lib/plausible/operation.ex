defmodule Plausible.Operation do
  @moduledoc """
  An operation that the public API and the MCP server share. Example use:

      use Plausible.Operation,
        name: "list_sites",
        title: "List sites",
        description: "...",
        scope: "sites:read:*",
        input_schema_path: "priv/json-schemas/list-sites-schema.json"

  An operation defines two callbacks. `c:authorize/1` decides whether the
  credential may run the operation, and `c:execute/3` does the work.

  `use Plausible.Operation` generates `run/3`, the only way to run the
  operation. A caller, such as a REST controller or an MCP tool, resolves a
  `Plausible.Auth.CredentialContext` and passes it with the input:

      Plausible.Operation.ListSites.run(credential_context, input, opts)

  `run/3` authorizes the context, validates the input against the input
  schema, and only then calls `c:execute/3`. The `opts` gets passed down to
  `c:execute/3` as-is. It can carry request details that do not belong in
  CredentialContext, such as `now` or `debug_metadata`.
  """

  alias Plausible.Auth.CredentialContext

  @type input() :: map()
  @type schema_errors() :: [{message :: String.t(), path :: String.t()}]

  @callback name() :: String.t()
  @callback title() :: String.t()
  @callback description() :: String.t()
  @callback scope() :: String.t()
  @callback input_schema() :: map()
  @callback format_input_schema_errors(schema_errors(), input()) :: String.t()
  @callback authorize(CredentialContext.t()) :: :ok | {:error, atom()}
  @callback execute(CredentialContext.t(), input(), keyword()) ::
              {:ok, term()} | {:error, term()}

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour Plausible.Operation

      @operation_name Keyword.fetch!(opts, :name)
      @operation_title Keyword.fetch!(opts, :title)
      @operation_description Keyword.fetch!(opts, :description)
      @operation_scope Keyword.fetch!(opts, :scope)

      @input_schema_path Keyword.fetch!(opts, :input_schema_path)
      @external_resource @input_schema_path

      resolve_input_schema = Keyword.get(opts, :resolve_input_schema, &Function.identity/1)

      @input_schema Application.app_dir(:plausible, @input_schema_path)
                    |> File.read!()
                    |> Jason.decode!()
                    |> resolve_input_schema.()

      @resolved_input_schema ExJsonSchema.Schema.resolve(@input_schema)

      @impl Plausible.Operation
      def name, do: @operation_name

      @impl Plausible.Operation
      def title, do: @operation_title

      @impl Plausible.Operation
      def description, do: @operation_description

      @impl Plausible.Operation
      def scope, do: @operation_scope

      @impl Plausible.Operation
      def input_schema, do: @input_schema

      @impl Plausible.Operation
      def format_input_schema_errors(errors, _input) do
        Enum.map_join(errors, "\n", fn {error, path} -> "#{path}: #{error}" end)
      end

      defoverridable format_input_schema_errors: 2

      @spec run(Plausible.Auth.CredentialContext.t(), Plausible.Operation.input(), keyword()) ::
              {:ok, term()} | {:error, atom() | Plausible.Operation.InputSchemaError.t() | term()}
      def run(%Plausible.Auth.CredentialContext{} = credential_context, input, opts \\ []) do
        with :ok <- authorize(credential_context),
             :ok <- validate_input(input) do
          execute(credential_context, input, opts)
        end
      end

      # Public only for the docs query route, which runs the query without the
      # operation. Make it private when that route uses `run/3`.
      @spec validate_input(Plausible.Operation.input()) ::
              :ok | {:error, Plausible.Operation.InputSchemaError.t()}
      def validate_input(input) do
        case ExJsonSchema.Validator.validate(@resolved_input_schema, input) do
          :ok ->
            :ok

          {:error, errors} ->
            {:error,
             %Plausible.Operation.InputSchemaError{
               message: format_input_schema_errors(errors, input)
             }}
        end
      end
    end
  end
end
