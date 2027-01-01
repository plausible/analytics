defmodule PlausibleWeb.MCP.Tools do
  @moduledoc """
  The tools the MCP server offers, and how to call them.
  """

  import Plug.Conn, only: [assign: 3]

  alias Plausible.Auth.CredentialContext
  alias PlausibleWeb.MCP.Tools.{ListSites, QueryStats}

  @test_tools Application.compile_env(:plausible, [__MODULE__, :test_tools], [])
  @tools [ListSites, QueryStats] ++ @test_tools

  @definitions Enum.map(@tools, & &1.definition())
  @tools_by_name Map.new(@tools, &{&1.definition().name, &1})

  def list, do: @definitions

  def fetch(name), do: Map.fetch(@tools_by_name, name)

  def assign_site(conn, tool, %{"site_id" => domain}) when is_binary(domain) do
    with true <- Map.get(tool.access_requirements(), :site_scoped?, false),
         {:ok, credential_context} <-
           CredentialContext.put_site(conn.assigns.credential_context, domain) do
      Plausible.OpenTelemetry.add_site_attributes(credential_context.site)
      assign(conn, :credential_context, credential_context)
    else
      _ -> conn
    end
  end

  def assign_site(conn, _tool, _arguments), do: conn

  def call(conn, tool, arguments) do
    credential_context = conn.assigns.credential_context
    requirements = tool.access_requirements()

    case check_requirements(credential_context, requirements, arguments) do
      :ok -> tool.call(conn, arguments)
      {:error, reason} -> error(reason, credential_context, requirements, arguments)
    end
  end

  defp check_requirements(credential_context, requirements, arguments) do
    with :ok <- CredentialContext.require_scope(credential_context, requirements.scope),
         :ok <- CredentialContext.require_team_role(credential_context, requirements.roles),
         :ok <- maybe_require_unlocked_team(credential_context, requirements),
         :ok <- validate_arguments(arguments) do
      maybe_require_site(credential_context, requirements)
    end
  end

  defp maybe_require_unlocked_team(credential_context, requirements) do
    if Map.get(requirements, :can_be_used_with_locked_team?, false),
      do: :ok,
      else: CredentialContext.require_unlocked_team(credential_context)
  end

  defp maybe_require_site(credential_context, requirements) do
    if Map.get(requirements, :site_scoped?, false),
      do: CredentialContext.require_site(credential_context),
      else: :ok
  end

  defp validate_arguments(arguments) when is_map(arguments) or is_nil(arguments), do: :ok
  defp validate_arguments(_arguments), do: {:error, :invalid_arguments}

  defp error(:insufficient_scope, _credential_context, requirements, _arguments),
    do: {:error, :insufficient_scope, requirements.scope}

  defp error(:insufficient_role, credential_context, requirements, _arguments) do
    {:error, :insufficient_role,
     "Your role in this team (#{credential_context.team_role}) does not permit this action. It requires one of: " <>
       Enum.map_join(requirements.roles, ", ", &to_string/1)}
  end

  defp error(:team_locked, _credential_context, _requirements, _arguments) do
    {:error, :site_locked,
     "This team is locked due to missing active subscription. In order to use this tool, the team owner should subscribe to a suitable plan."}
  end

  defp error(:invalid_arguments, _credential_context, _requirements, _arguments),
    do: {:error, :failed_schema_validation, "Tool arguments must be an object"}

  defp error(:site_not_found, _credential_context, _requirements, %{"site_id" => domain})
       when is_binary(domain) do
    {:error, :site_not_found,
     "Site #{domain} not found. Use list_sites to see the sites you can query."}
  end

  defp error(:site_not_found, _credential_context, _requirements, _arguments),
    do:
      {:error, :missing_site_id,
       "Missing site_id. Use list_sites to see the sites you can query."}
end
