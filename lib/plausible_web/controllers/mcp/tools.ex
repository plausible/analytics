defmodule PlausibleWeb.MCP.Tools do
  @moduledoc """
  The tools the MCP server offers, and how to call them.
  """

  import Plug.Conn, only: [assign: 3]

  alias Plausible.Auth.CredentialContext
  alias Plausible.OAuth.ProtectedResources
  alias PlausibleWeb.MCP.Tools.{ListSites, QueryStats}

  @test_tools Application.compile_env(:plausible, [__MODULE__, :test_tools], [])
  @tools [ListSites, QueryStats] ++ @test_tools

  @definitions Enum.map(@tools, & &1.definition())
  @tools_by_name Map.new(@tools, &{&1.definition().name, &1})

  for tool <- @tools do
    ProtectedResources.scope!(ProtectedResources.mcp(), tool.operation().scope())
  end

  def list, do: @definitions

  def fetch(name), do: Map.fetch(@tools_by_name, name)

  def assign_site(conn, tool, %{"site_id" => domain}) when is_binary(domain) do
    with site_opts when is_list(site_opts) <- tool.operation().site_opts(),
         {:ok, credential_context} <-
           CredentialContext.put_site(conn.assigns.credential_context, domain, site_opts) do
      Plausible.OpenTelemetry.add_site_attributes(credential_context.site)
      assign(conn, :credential_context, credential_context)
    else
      _ -> conn
    end
  end

  def assign_site(conn, _tool, _arguments), do: conn

  def call(conn, tool, arguments) do
    operation = tool.operation()

    with :ok <- validate_arguments(arguments),
         :ok <- operation.authorize(conn.assigns.credential_context) do
      tool.call(conn, arguments || %{})
    else
      {:error, reason} -> error(reason, operation, arguments)
    end
  end

  defp validate_arguments(arguments) when is_map(arguments) or is_nil(arguments), do: :ok
  defp validate_arguments(_arguments), do: {:error, :invalid_arguments}

  defp error(:insufficient_scope, operation, _arguments),
    do: {:error, :insufficient_scope, operation.scope()}

  defp error(:insufficient_role, _operation, _arguments),
    do: {:error, :insufficient_role, "Your role does not permit this action."}

  defp error(:team_locked, _operation, _arguments) do
    {:error, :site_locked,
     "This team is locked due to missing active subscription. In order to use this tool, the team owner should subscribe to a suitable plan."}
  end

  defp error(:invalid_arguments, _operation, _arguments),
    do: {:error, :failed_schema_validation, "Tool arguments must be an object"}

  defp error(:site_not_found, _operation, %{"site_id" => domain}) when is_binary(domain) do
    {:error, :site_not_found,
     "Site #{domain} not found. Use list_sites to see the sites you can query."}
  end

  defp error(:site_not_found, _operation, _arguments),
    do:
      {:error, :missing_site_id,
       "Missing site_id. Use list_sites to see the sites you can query."}
end
