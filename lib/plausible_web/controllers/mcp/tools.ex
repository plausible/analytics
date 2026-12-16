defmodule PlausibleWeb.MCP.Tools do
  @moduledoc """
  The tools the MCP server offers, and how to call them.
  """

  import Plug.Conn, only: [assign: 3]

  alias Plausible.Auth.Access
  alias PlausibleWeb.MCP.Tools.{ListSites, QueryStats}

  @test_tools Application.compile_env(:plausible, [__MODULE__, :test_tools], [])
  @tools [ListSites, QueryStats] ++ @test_tools

  @definitions Enum.map(@tools, & &1.definition())
  @tools_by_name Map.new(@tools, &{&1.definition().name, &1})

  def list, do: @definitions

  def fetch(name), do: Map.fetch(@tools_by_name, name)

  def assign_site(conn, tool, %{"site_id" => domain}) when is_binary(domain) do
    with true <- Map.get(tool.access_requirements(), :site_scoped?, false),
         {:ok, access} <- Access.put_site(conn.assigns.access, domain) do
      Plausible.OpenTelemetry.add_site_attributes(access.site)
      assign(conn, :access, access)
    else
      _ -> conn
    end
  end

  def assign_site(conn, _tool, _arguments), do: conn

  def call(conn, tool, arguments) do
    access = conn.assigns.access
    requirements = tool.access_requirements()

    case check_access(access, requirements, arguments) do
      :ok -> tool.call(conn, arguments)
      {:error, reason} -> error(reason, access, requirements, arguments)
    end
  end

  defp check_access(access, requirements, arguments) do
    with :ok <- Access.require_scope(access, requirements.scope),
         :ok <- Access.require_team_role(access, requirements.roles),
         :ok <- maybe_require_unlocked_team(access, requirements),
         :ok <- validate_arguments(arguments) do
      maybe_require_site(access, requirements)
    end
  end

  defp maybe_require_unlocked_team(access, requirements) do
    if Map.get(requirements, :can_be_used_with_locked_team?, false),
      do: :ok,
      else: Access.require_unlocked_team(access)
  end

  defp maybe_require_site(access, requirements) do
    if Map.get(requirements, :site_scoped?, false),
      do: Access.require_site(access),
      else: :ok
  end

  defp validate_arguments(arguments) when is_map(arguments) or is_nil(arguments), do: :ok
  defp validate_arguments(_arguments), do: {:error, :invalid_arguments}

  defp error(:insufficient_scope, _access, requirements, _arguments),
    do: {:error, :insufficient_scope, requirements.scope}

  defp error(:insufficient_role, access, requirements, _arguments) do
    {:error, :insufficient_role,
     "Your role in this team (#{access.team_role}) does not permit this action. It requires one of: " <>
       Enum.map_join(requirements.roles, ", ", &to_string/1)}
  end

  defp error(:team_locked, _access, _requirements, _arguments) do
    {:error, :site_locked,
     "This team is locked due to missing active subscription. In order to use this tool, the team owner should subscribe to a suitable plan."}
  end

  defp error(:invalid_arguments, _access, _requirements, _arguments),
    do: {:error, :failed_schema_validation, "Tool arguments must be an object"}

  defp error(:site_not_found, _access, _requirements, %{"site_id" => domain})
       when is_binary(domain) do
    {:error, :site_not_found,
     "Site #{domain} not found. Use list_sites to see the sites you can query."}
  end

  defp error(:site_not_found, _access, _requirements, _arguments),
    do:
      {:error, :missing_site_id,
       "Missing site_id. Use list_sites to see the sites you can query."}
end
