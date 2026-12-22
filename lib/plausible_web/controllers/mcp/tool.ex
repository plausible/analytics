defmodule PlausibleWeb.MCP.Tool do
  @moduledoc """
  The behaviour of a single MCP tool. See `PlausibleWeb.MCP.Tools` for a
  list of all tools.

  `definition/0` is the tool definition from the MCP spec, as `tools/list`
  serves it. A tool whose `site_scoped?/0` returns `true` takes a `site_id`
  argument. If the caller's team has that site, the site is in
  `conn.assigns.credential_context.site`.

  Every MCP tool is based on a `Plausible.Operation`. Defining a tool should
  be as simple as `use PlausibleWeb.MCP.Tool`, providing it the operation,
  and optionally the `site_scoped?` boolean (default is false):

      use PlausibleWeb.MCP.Tool,
        operation: Plausible.Operation.QueryStats,
        site_scoped?: true

  The definition then comes from the operation, and `call/2` runs it. The
  operation decides who may use the tool.
  """

  @callback definition() :: %{
              required(:name) => String.t(),
              required(:title) => String.t(),
              required(:description) => String.t(),
              required(:inputSchema) => map(),
              required(:annotations) =>
                %{required(:readOnlyHint) => true}
                | %{required(:destructiveHint) => true, optional(atom()) => term()}
            }

  @callback site_scoped?() :: boolean()

  @callback call(Plug.Conn.t(), arguments :: map() | nil) ::
              {:ok, term()}
              | {:error, :insufficient_scope, scope :: String.t()}
              | {:error, atom(), String.t()}

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour PlausibleWeb.MCP.Tool

      @operation Keyword.fetch!(opts, :operation)
      @site_scoped? Keyword.get(opts, :site_scoped?, false)

      @definition %{
        name: @operation.name(),
        title: @operation.title(),
        description: @operation.description(),
        inputSchema: Plausible.Stats.JSONSchema.Utils.to_draft_2020_12(@operation.input_schema()),
        annotations: %{readOnlyHint: true}
      }

      @impl PlausibleWeb.MCP.Tool
      def definition, do: @definition

      @impl PlausibleWeb.MCP.Tool
      def site_scoped?, do: @site_scoped?

      @impl PlausibleWeb.MCP.Tool
      def call(conn, arguments) do
        arguments = arguments || %{}

        case @operation.run(conn.assigns.credential_context, arguments,
               debug_metadata: PlausibleWeb.ControllerHelpers.debug_metadata(conn),
               now: conn.private[:now]
             ) do
          # Some results, such as `QueryResult`, only implement `Jason.Encoder`,
          # so they are encoded here rather than by `text_content/1`.
          {:ok, result} -> {:ok, Jason.encode!(result)}
          {:error, :insufficient_scope} -> {:error, :insufficient_scope, @operation.scope()}
          {:error, error} -> PlausibleWeb.MCP.Tools.error(error, arguments)
        end
      end
    end
  end
end
