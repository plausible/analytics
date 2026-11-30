defmodule PlausibleWeb.MCP.Tools do
  @moduledoc """
  The tools the MCP server offers, and how to call them.
  """

  alias PlausibleWeb.MCP.Tool
  alias PlausibleWeb.MCP.Tools.{ListSites, QueryStats}

  @test_tools Application.compile_env(:plausible, [__MODULE__, :test_tools], [])
  @tools [ListSites, QueryStats] ++ @test_tools

  @public_specs Enum.map(@tools, &Tool.public_spec/1)
  @tools_by_name Map.new(@tools, &{&1.spec().name, &1})

  def list, do: @public_specs

  def fetch(name), do: Map.fetch(@tools_by_name, name)

  def call(conn, tool, tool_args) do
    spec = tool.spec()

    with :ok <- require_scope(conn, spec.scope),
         :ok <- require_role(conn, spec.roles),
         :ok <- maybe_require_unlocked_team(conn, spec) do
      tool.call(conn, tool_args)
    end
  end

  defp require_scope(conn, scope) do
    if scope in (conn.assigns[:oauth_scopes] || []) do
      :ok
    else
      {:error, :insufficient_scope, scope}
    end
  end

  defp require_role(conn, roles) do
    role = conn.assigns[:current_team_role]

    if role in roles do
      :ok
    else
      {:error, :insufficient_role,
       "Your role in this team (#{role}) does not permit this action. It requires one of: " <>
         Enum.map_join(roles, ", ", &to_string/1)}
    end
  end

  defp maybe_require_unlocked_team(conn, spec) do
    if Map.get(spec, :can_be_used_with_locked_team?, false) or
         not Plausible.Teams.locked?(conn.assigns.current_team) do
      :ok
    else
      {:error, :site_locked,
       "This team is locked due to missing active subscription. In order to use this tool, the team owner should subscribe to a suitable plan."}
    end
  end
end
