defmodule PlausibleWeb.MCP.TestTools do
  @moduledoc """
  MCP tools that the MCP conformance suite calls in the E2E tests.
  `config/e2e_test.exs` adds them to `PlausibleWeb.MCP.Tools`.
  """

  alias Plausible.Auth.Scopes
  alias Plausible.OAuth.ProtectedResources
  alias Plausible.Teams.Membership

  def spec(name, description) do
    %{
      name: name,
      scope: ProtectedResources.scope!(ProtectedResources.mcp(), Scopes.sites_read()),
      roles: Membership.roles!([:owner, :admin, :editor, :billing, :viewer]),
      can_be_used_with_locked_team?: true,
      description: description,
      inputSchema: %{type: "object", properties: %{}, additionalProperties: false}
    }
  end

  defmodule SimpleText do
    @moduledoc false
    @behaviour PlausibleWeb.MCP.Tool

    @impl true
    def spec, do: PlausibleWeb.MCP.TestTools.spec("test_simple_text", "Returns simple text.")

    @impl true
    def call(_conn, _tool_args), do: {:ok, "This is a simple text response for testing."}
  end

  defmodule ErrorHandling do
    @moduledoc false
    @behaviour PlausibleWeb.MCP.Tool

    @impl true
    def spec, do: PlausibleWeb.MCP.TestTools.spec("test_error_handling", "Returns a tool error.")

    @impl true
    def call(_conn, _tool_args),
      do: {:error, :test_error, "This tool intentionally returns an error for testing"}
  end
end
