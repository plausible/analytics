defmodule PlausibleWeb.Api.ExternalQueryApiController do
  @moduledoc false

  use PlausibleWeb, :controller
  use Plausible.Repo
  use PlausibleWeb.Plugs.ErrorHandler

  alias Plausible.Auth.CredentialContext
  alias Plausible.Billing.Feature
  alias Plausible.Operation.{InputSchemaError, QueryStats}
  alias Plausible.Stats.{Query, QueryError}
  alias PlausibleWeb.Api.{AuthErrors, RateLimit}

  @scope "stats:read:*"
  @site_opts [include_consolidated?: true]

  def query(%{assigns: %{credential_context: %CredentialContext{}}} = conn, params) do
    with {:ok, conn} <- resolve(conn, params["site_id"]),
         {:ok, conn} <- check_limits_and_plan(conn) do
      case QueryStats.run(conn.assigns.credential_context, params,
             debug_metadata: debug_metadata(conn),
             now: conn.private[:now]
           ) do
        {:ok, results} -> json(conn, results)
        error -> refuse(conn, error)
      end
    end
  end

  # Requests to the docs are authorized in the router.
  def query(conn, params) do
    run_query(conn, Repo.preload(conn.assigns.site, :owners), params)
  end

  def schema(conn, _params) do
    json(conn, QueryStats.input_schema())
  end

  defp run_query(conn, site, params) do
    with :ok <- QueryStats.validate_input(params),
         {:ok, query} <-
           Query.parse_and_build(site, params,
             debug_metadata: debug_metadata(conn),
             now: conn.private[:now]
           ) do
      results = Plausible.Stats.query(site, query)
      json(conn, results)
    else
      error -> refuse(conn, error)
    end
  end

  defp resolve(conn, site_id) do
    with :ok <- CredentialContext.require_scope(conn.assigns.credential_context, @scope),
         {:ok, credential_context} <- resolve_site(conn.assigns.credential_context, site_id) do
      Plausible.OpenTelemetry.add_site_attributes(
        credential_context.site,
        credential_context.credential
      )

      {:ok, assign(conn, :credential_context, credential_context)}
    else
      error -> refuse(conn, error)
    end
  end

  defp resolve_site(%CredentialContext{credential_team_id: nil} = credential_context, site_id) do
    with {:ok, credential_context} <- put_site(credential_context, site_id),
         :ok <- RateLimit.check_hourly(credential_context.credential, credential_context.team) do
      {:ok, credential_context}
    end
  end

  defp resolve_site(credential_context, site_id) do
    with {:ok, credential_context} <-
           CredentialContext.resolve_credential_team(credential_context),
         :ok <- RateLimit.check_hourly(credential_context.credential, credential_context.team) do
      put_site(credential_context, site_id)
    end
  end

  defp put_site(_access, site_id) when site_id in [nil, ""], do: {:error, :missing_site_id}

  defp put_site(%CredentialContext{credential_team_id: nil} = credential_context, site_id),
    do:
      CredentialContext.resolve_legacy_credential_team_by_site(
        credential_context,
        site_id,
        @site_opts
      )

  defp put_site(credential_context, site_id),
    do: CredentialContext.put_site(credential_context, site_id, @site_opts)

  # The Stats API feature applies to API keys only, so it is checked here and
  # not in `QueryStats.authorize/1`. It must run before `QueryStats.run/3`.
  #
  # `QueryStats.authorize/1` also checks the lock, but too late: a locked team
  # often has no plan with the Stats API, and would get "upgrade required"
  # instead of "site locked". So the lock is checked here first as well.
  defp check_limits_and_plan(conn) do
    credential_context = conn.assigns.credential_context

    with :ok <- CredentialContext.require_unlocked_team(credential_context),
         :ok <- CredentialContext.require_feature(credential_context, Feature.StatsAPI) do
      {:ok, conn}
    else
      error -> refuse(conn, error)
    end
  end

  defp refuse(conn, {:error, %error{code: code, message: message}})
       when error in [InputSchemaError, QueryError] do
    Plausible.OpenTelemetry.add_error_attribute(code)

    conn
    |> put_status(400)
    |> json(%{error: message})
  end

  defp refuse(conn, {:error, :team_locked}), do: refuse(conn, {:error, :site_locked})
  defp refuse(conn, {:error, :not_a_member}), do: refuse(conn, {:error, :site_not_found})
  defp refuse(conn, error), do: AuthErrors.send_error(conn, @scope, error)
end
