defmodule PlausibleWeb.MCP.TestTools do
  @moduledoc """
  MCP tools that the MCP conformance suite calls in the E2E tests.
  `config/e2e_test.exs` adds them to `PlausibleWeb.MCP.Tools`.
  """

  alias Plausible.Auth.Scopes
  alias Plausible.OAuth.ProtectedResources
  alias Plausible.Teams.Membership

  def definition(name, title, description) do
    %{
      name: name,
      title: title,
      description: description,
      inputSchema: %{type: "object", properties: %{}, additionalProperties: false},
      annotations: %{readOnlyHint: true, openWorldHint: false, destructiveHint: false}
    }
  end

  def access_requirements do
    %{
      scope: ProtectedResources.scope!(ProtectedResources.mcp(), Scopes.sites_read()),
      roles: Membership.roles!([:owner, :admin, :editor, :billing, :viewer]),
      can_be_used_with_locked_team?: true
    }
  end

  defmodule SimpleText do
    @moduledoc false
    @behaviour PlausibleWeb.MCP.Tool

    @impl true
    def definition,
      do:
        PlausibleWeb.MCP.TestTools.definition(
          "test_simple_text",
          "Simple text",
          "Returns simple text."
        )

    @impl true
    def access_requirements, do: PlausibleWeb.MCP.TestTools.access_requirements()

    @impl true
    def call(_conn, _arguments), do: {:ok, "This is a simple text response for testing."}
  end

  defmodule ErrorHandling do
    @moduledoc false
    @behaviour PlausibleWeb.MCP.Tool

    @impl true
    def definition,
      do:
        PlausibleWeb.MCP.TestTools.definition(
          "test_error_handling",
          "Error handling",
          "Returns a tool error."
        )

    @impl true
    def access_requirements, do: PlausibleWeb.MCP.TestTools.access_requirements()

    @impl true
    def call(_conn, _arguments),
      do: {:error, :test_error, "This tool intentionally returns an error for testing"}
  end
end
