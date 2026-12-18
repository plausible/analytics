defmodule Plausible.Operation do
  @moduledoc """
  An operation that the public API and the MCP server share.

      use Plausible.Operation,
        name: "list_sites",
        title: "List sites",
        description: "...",
        input_schema: "priv/json-schemas/list-sites-schema.json"

  The caller builds a `Plausible.Operation.Context`, calls `run/3` and renders
  the result. `run/3` authorizes the context, then validates the input against
  the input schema, then calls `c:execute/2`. Do not call `c:execute/2` directly.

  ## Customization

    * `:resolve_input_schema` - an option that takes a function. It receives the
      decoded JSON file and returns the schema to expose and to validate against.
      It runs at compile time. By default, the schema does not change.
    * `c:format_input_schema_errors/2` - override it to change the message of
      the `Plausible.Operation.InputSchemaError`.
  """

  alias Plausible.Operation.{Context, InputSchemaError}

  @type input() :: map()
  @type schema_errors() :: [{message :: String.t(), path :: String.t()}]

  @callback name() :: String.t()
  @callback title() :: String.t()
  @callback description() :: String.t()
  @callback input_schema() :: map()
  @callback resolved_input_schema() :: ExJsonSchema.Schema.Root.t()
  @callback format_input_schema_errors(schema_errors(), input()) :: String.t()
  @callback authorize(Context.t()) :: :ok | {:error, atom()}
  @callback execute(Context.t(), input()) :: {:ok, term()} | {:error, term()}

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour Plausible.Operation

      @operation_name Keyword.fetch!(opts, :name)
      @operation_title Keyword.fetch!(opts, :title)
      @operation_description Keyword.fetch!(opts, :description)

      @input_schema_path Keyword.fetch!(opts, :input_schema)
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
      def input_schema, do: @input_schema

      @impl Plausible.Operation
      def resolved_input_schema, do: @resolved_input_schema

      @impl Plausible.Operation
      def format_input_schema_errors(errors, _input) do
        Enum.map_join(errors, "\n", fn {error, path} -> "#{path}: #{error}" end)
      end

      defoverridable format_input_schema_errors: 2
    end
  end

  @spec run(module(), Context.t(), input()) ::
          {:ok, term()} | {:error, atom() | InputSchemaError.t() | term()}
  def run(operation, %Context{} = context, input) do
    with :ok <- operation.authorize(context),
         :ok <- validate_input(operation, input) do
      operation.execute(context, input)
    end
  end

  defp validate_input(operation, input) do
    case ExJsonSchema.Validator.validate(operation.resolved_input_schema(), input) do
      :ok ->
        :ok

      {:error, errors} ->
        {:error, %InputSchemaError{message: operation.format_input_schema_errors(errors, input)}}
    end
  end
end
