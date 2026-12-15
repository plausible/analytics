defmodule PlausibleWeb.MCP.OperationTool do
  @moduledoc """
  Serves a `Plausible.Operation` as an MCP tool, taking its name, scope,
  input schema, roles and site scoping from the operation:

      use PlausibleWeb.MCP.OperationTool,
        operation: GetSite,
        title: "Get site",
        description: "..."
  """

  import PlausibleWeb.ControllerHelpers, only: [debug_metadata: 1]

  alias Plausible.Operation

  defmacro __using__(opts) do
    quote bind_quoted: [opts: opts] do
      @behaviour PlausibleWeb.MCP.Tool

      @operation Keyword.fetch!(opts, :operation)

      @definition %{
        name: @operation.name(),
        title: Keyword.fetch!(opts, :title),
        description: Keyword.fetch!(opts, :description),
        inputSchema:
          Plausible.Stats.JSONSchema.Utils.to_draft_2020_12(@operation.mcp_input_schema()),
        annotations: %{readOnlyHint: true}
      }

      @access_requirements %{
        scope:
          Plausible.OAuth.ProtectedResources.scope!(
            Plausible.OAuth.ProtectedResources.mcp(),
            @operation.scope()
          ),
        roles: Keyword.fetch!(@operation.roles(), :team),
        site_scoped?: @operation.site_scoped?(),
        can_be_used_with_locked_team?: not @operation.site_scoped?()
      }

      @impl true
      def definition, do: @definition

      @impl true
      def access_requirements, do: @access_requirements

      @impl true
      def call(conn, arguments),
        do: PlausibleWeb.MCP.OperationTool.call(conn, @operation, arguments)
    end
  end

  def call(conn, operation, arguments) do
    arguments = arguments || %{}

    case Operation.run(operation, context(conn), arguments) do
      # Results may implement only `Jason.Encoder`, which `text_content/1` does not use.
      {:ok, result} ->
        {:ok, Jason.encode!(result)}

      {:error, {:invalid_input, code, message}} ->
        {:error, code, message}

      {:error, :site_not_found} ->
        {:error, :site_not_found,
         "Site #{arguments["site_id"]} not found. Use list_sites to see the sites you can query."}

      {:error, :team_locked} ->
        {:error, :site_locked,
         "This team is locked due to missing active subscription. In order to use this tool, the team owner should subscribe to a suitable plan."}
    end
  end

  defp context(conn) do
    %Operation.Context{
      user: conn.assigns.current_user,
      team: conn.assigns.current_team,
      site: conn.assigns[:site],
      team_role: conn.assigns[:team_role],
      guest_role: conn.assigns[:guest_role],
      now: conn.private[:now],
      interface: :mcp,
      debug_metadata: if(conn.assigns[:site], do: debug_metadata(conn), else: %{})
    }
  end
end
