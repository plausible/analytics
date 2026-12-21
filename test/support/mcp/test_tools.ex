defmodule PlausibleWeb.MCP.TestTools do
  @moduledoc """
  MCP tools that the MCP conformance suite calls in the E2E tests.
  `config/e2e_test.exs` adds them to `PlausibleWeb.MCP.Tools`.
  """

  defmodule Operation do
    @moduledoc false
    @behaviour Plausible.Operation

    @impl true
    def scope, do: Plausible.Auth.Scopes.sites_read()

    @impl true
    def authorize(credential_context),
      do: Plausible.Auth.CredentialContext.require_scope(credential_context, scope())

    @impl true
    def site_opts, do: nil

    @impl true
    def input_schema,
      do: %{"type" => "object", "properties" => %{}, "additionalProperties" => false}

    @impl true
    def execute(_credential_context, _input, _opts), do: {:ok, nil}
  end

  def definition(name, title, description) do
    %{
      name: name,
      title: title,
      description: description,
      inputSchema: PlausibleWeb.MCP.TestTools.Operation.input_schema(),
      annotations: %{readOnlyHint: true}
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
    def operation, do: PlausibleWeb.MCP.TestTools.Operation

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
    def operation, do: PlausibleWeb.MCP.TestTools.Operation

    @impl true
    def call(_conn, _arguments),
      do: {:error, :test_error, "This tool intentionally returns an error for testing"}
  end
end
