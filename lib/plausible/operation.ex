defmodule Plausible.Operation do
  @moduledoc """
  An operation that the REST API and the MCP server share. Each interface
  resolves the `Plausible.Auth.CredentialContext`, calls `c:authorize/1`
  and `c:execute/3`, and maps the errors to its own format. Interface-only
  gating, such as plan features, is checked by the interface.

      use Plausible.Operation, input_schema: "priv/json-schemas/list-sites-schema.json"

  loads the JSON schema of the input at compile time, dropping the parts
  marked `"$comment": "only :ee"` on CE. `c:execute/3` validates its input
  with `validate_input/1`, so every interface applies the schema.
  """

  use Plausible

  alias Plausible.Auth.CredentialContext
  alias Plausible.Stats.JSONSchema.Utils

  @type schema_errors() :: [{message :: String.t(), path :: String.t()}]

  @callback scope() :: String.t()

  @doc """
  Options for `CredentialContext` to look up the site in `site_id`, or `nil`
  when the operation takes no site.
  """
  @callback site_opts() :: [include_consolidated?: boolean()] | nil

  @doc """
  Runs the `CredentialContext.require_*` checks, the scope first.
  """
  @callback authorize(CredentialContext.t()) :: :ok | {:error, atom()}

  @doc """
  Input errors are `{:error, code, message}`.
  """
  @callback execute(CredentialContext.t(), input :: map(), opts :: keyword()) ::
              {:ok, term()} | {:error, atom(), String.t()}

  @callback input_schema() :: map()

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour Plausible.Operation

      @input_schema_path Keyword.fetch!(opts, :input_schema)
      @external_resource @input_schema_path

      @input_schema Plausible.Operation.load_input_schema!(@input_schema_path)
      @resolved_input_schema ExJsonSchema.Schema.resolve(@input_schema)

      @impl Plausible.Operation
      def input_schema, do: @input_schema

      @doc "Override to reword the messages of `validate_input/1`."
      @spec format_input_errors(Plausible.Operation.schema_errors(), map()) :: String.t()
      def format_input_errors(errors, _input) do
        Enum.map_join(errors, "\n", fn {error, path} -> "#{path}: #{error}" end)
      end

      defoverridable format_input_errors: 2

      @spec validate_input(map()) :: :ok | {:error, :failed_schema_validation, String.t()}
      def validate_input(input) do
        case ExJsonSchema.Validator.validate(@resolved_input_schema, input) do
          :ok ->
            :ok

          {:error, errors} ->
            {:error, :failed_schema_validation, format_input_errors(errors, input)}
        end
      end
    end
  end

  @doc false
  def load_input_schema!(path) do
    Application.app_dir(:plausible, path)
    |> File.read!()
    |> Jason.decode!()
    |> Utils.traverse(fn
      %{"$comment" => "only :ee"} = value ->
        if(ee?(), do: Map.delete(value, "$comment"), else: :remove)

      value ->
        value
    end)
  end
end
