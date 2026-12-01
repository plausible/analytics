defmodule PlausibleWeb.MCP.Tools do
  @moduledoc """
  The tools the MCP server offers, and how to call them.
  """

  alias PlausibleWeb.MCP.Tools.{ListSites, QueryStats}

  @test_tools Application.compile_env(:plausible, [__MODULE__, :test_tools], [])
  @tools [ListSites, QueryStats] ++ @test_tools

  @definitions Enum.map(@tools, & &1.definition())
  @tools_by_name Map.new(@tools, &{&1.definition().name, &1})

  def list, do: @definitions

  def fetch(name), do: Map.fetch(@tools_by_name, name)

  @spec call(Plug.Conn.t(), module(), term()) ::
          {:ok, value :: term(), Plug.Conn.t()}
          | {:error, code :: atom(), message :: String.t(), Plug.Conn.t()}
          | {:insufficient_scope, scope :: String.t()}
  def call(conn, tool, arguments) do
    requirements = tool.access_requirements()

    with :ok <- require_scope(conn, requirements.scope),
         :ok <- require_role(conn, requirements.roles),
         :ok <- maybe_require_unlocked_team(conn, requirements) do
      tool.call(conn, arguments)
    else
      {:error, code, message} -> {:error, code, message, conn}
      {:insufficient_scope, _scope} = error -> error
    end
  end

  defp require_scope(conn, scope) do
    if scope in (conn.assigns[:oauth_scopes] || []) do
      :ok
    else
      {:insufficient_scope, scope}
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

  defp maybe_require_unlocked_team(conn, requirements) do
    if Map.get(requirements, :can_be_used_with_locked_team?, false) or
         not Plausible.Teams.locked?(conn.assigns.current_team) do
      :ok
    else
      {:error, :site_locked,
       "This team is locked due to missing active subscription. In order to use this tool, the team owner should subscribe to a suitable plan."}
    end
  end
end
