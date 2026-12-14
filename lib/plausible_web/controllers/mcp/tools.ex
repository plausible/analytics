defmodule PlausibleWeb.MCP.Tools do
  @moduledoc """
  The tools the MCP server offers, and how to call them.
  """

  import Plug.Conn, only: [assign: 3]

  alias PlausibleWeb.MCP.Tools.{GetSite, ListSites, QueryStats}

  @test_tools Application.compile_env(:plausible, [__MODULE__, :test_tools], [])
  @tools [ListSites, GetSite, QueryStats] ++ @test_tools

  @definitions Enum.map(@tools, & &1.definition())
  @tools_by_name Map.new(@tools, &{&1.definition().name, &1})

  def list, do: @definitions

  def fetch(name), do: Map.fetch(@tools_by_name, name)

  # MCP grants are scoped to a team: only its members find its sites, and
  # only by their current domain.
  def assign_site(conn, tool, %{"site_id" => domain}) when is_binary(domain) do
    team = conn.assigns.current_team

    with true <- Map.get(tool.access_requirements(), :site_scoped?, false),
         %{site: site, team_role: team_role} = site_with_roles
         when site.team_id == team.id and team_role not in [nil, :guest] <-
           Plausible.Sites.get_with_roles(conn.assigns.current_user, domain) do
      Plausible.OpenTelemetry.add_site_attributes(site)

      conn
      |> assign(:site, site)
      |> assign(:team_role, site_with_roles.team_role)
      |> assign(:guest_role, site_with_roles.guest_role)
    else
      _ -> conn
    end
  end

  def assign_site(conn, _tool, _arguments), do: conn

  def call(conn, tool, arguments) do
    requirements = tool.access_requirements()

    with :ok <- require_scope(conn, requirements.scope),
         :ok <- require_role(conn, requirements.roles),
         :ok <- maybe_require_unlocked_team(conn, requirements),
         :ok <- validate_arguments(arguments),
         :ok <- maybe_require_site(conn, requirements, arguments) do
      tool.call(conn, arguments)
    end
  end

  defp validate_arguments(arguments) when is_map(arguments) or is_nil(arguments), do: :ok

  defp validate_arguments(_arguments),
    do: {:error, :failed_schema_validation, "Tool arguments must be an object"}

  defp maybe_require_site(conn, requirements, arguments) do
    cond do
      not Map.get(requirements, :site_scoped?, false) ->
        :ok

      conn.assigns[:site] ->
        :ok

      is_binary(arguments["site_id"]) ->
        {:error, :site_not_found,
         "Site #{arguments["site_id"]} not found. Use list_sites to see the sites you can query."}

      true ->
        {:error, :missing_site_id,
         "Missing site_id. Use list_sites to see the sites you can query."}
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
