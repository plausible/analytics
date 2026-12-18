defmodule PlausibleWeb.MCP.Tools do
  @moduledoc """
  The tools the MCP server offers, and how to call them.
  """

  import Plug.Conn, only: [assign: 3]

  alias PlausibleWeb.MCP.Tools.{ListSites, QueryStats}

  @test_tools Application.compile_env(:plausible, [__MODULE__, :test_tools], [])
  @tools [ListSites, QueryStats] ++ @test_tools

  @definitions Enum.map(@tools, & &1.definition())
  @tools_by_name Map.new(@tools, &{&1.definition().name, &1})

  def list, do: @definitions

  def fetch(name), do: Map.fetch(@tools_by_name, name)

  def assign_site(conn, tool, %{"site_id" => domain}) when is_binary(domain) do
    with true <- Map.get(tool.access_requirements(), :site_scoped?, false),
         %Plausible.Site{} = site <-
           Plausible.Sites.get_for_team_member(
             conn.assigns.current_user,
             conn.assigns.current_team,
             domain
           ) do
      Plausible.OpenTelemetry.add_site_attributes(site)
      assign(conn, :site, site)
    else
      _ -> conn
    end
  end

  def assign_site(conn, _tool, _arguments), do: conn

  def call(conn, tool, arguments) do
    requirements = tool.access_requirements()

    with :ok <- require_scope(conn, requirements.scope),
         :ok <- validate_arguments(arguments) do
      tool.call(conn, arguments || %{})
    end
  end

  defp validate_arguments(arguments) when is_map(arguments) or is_nil(arguments), do: :ok

  defp validate_arguments(_arguments),
    do: {:error, :failed_schema_validation, "Tool arguments must be an object"}

  defp require_scope(conn, scope) do
    if scope in (conn.assigns[:oauth_scopes] || []) do
      :ok
    else
      {:error, :insufficient_scope, scope}
    end
  end
end
