defmodule PlausibleWeb.Api.ExternalQueryApiController do
  @moduledoc false

  use PlausibleWeb, :controller
  use Plausible.Repo
  use PlausibleWeb.Plugs.ErrorHandler

  alias Plausible.Auth.Access
  alias Plausible.Billing.Feature
  alias Plausible.Stats.{Query, QueryError}
  alias PlausibleWeb.Api.{AuthErrors, RateLimit}

  @scope "stats:read:*"
  @site_opts [include_consolidated?: true]

  def query(%{assigns: %{access: %Access{}}} = conn, params) do
    with {:ok, conn} <- resolve(conn, params["site_id"]),
         {:ok, conn} <- check_limits_and_plan(conn) do
      run_query(conn, Repo.preload(conn.assigns.access.site, :completed_imports), params)
    end
  end

  # Requests to the docs are authorized in the router.
  def query(conn, params) do
    run_query(conn, Repo.preload(conn.assigns.site, :owners), params)
  end

  def schema(conn, _params) do
    json(conn, Plausible.Stats.JSONSchema.raw_schema())
  end

  defp run_query(conn, site, params) do
    case Query.parse_and_build(site, params,
           debug_metadata: debug_metadata(conn),
           now: conn.private[:now]
         ) do
      {:ok, query} ->
        results = Plausible.Stats.query(site, query)
        json(conn, results)

      {:error, %QueryError{code: code, message: message}} ->
        Plausible.OpenTelemetry.add_error_attribute(code)

        conn
        |> put_status(400)
        |> json(%{error: message})
    end
  end

  defp resolve(conn, site_id) when site_id in [nil, ""],
    do: refuse(conn, {:error, :missing_site_id})

  defp resolve(conn, site_id) do
    with :ok <- Access.require_scope(conn.assigns.access, @scope),
         {:ok, access} <- resolve_site(conn.assigns.access, site_id) do
      Plausible.OpenTelemetry.add_site_attributes(access.site, access.credential)
      {:ok, assign(conn, :access, access)}
    else
      error -> refuse(conn, error)
    end
  end

  defp resolve_site(%Access{credential_team_id: nil} = access, site_id),
    do: Access.resolve_legacy_credential_team_by_site(access, site_id, @site_opts)

  defp resolve_site(access, site_id) do
    with {:ok, access} <- Access.resolve_credential_team(access) do
      Access.put_site(access, site_id, @site_opts)
    end
  end

  defp check_limits_and_plan(conn) do
    access = conn.assigns.access

    with :ok <- RateLimit.check_burst_and_hourly(access.credential, access.team),
         :ok <- Access.require_unlocked_team(access),
         :ok <- Access.require_feature(access, Feature.StatsAPI) do
      {:ok, conn}
    else
      error -> refuse(conn, error)
    end
  end

  defp refuse(conn, {:error, :team_locked}), do: refuse(conn, {:error, :site_locked})
  defp refuse(conn, {:error, :not_a_member}), do: refuse(conn, {:error, :site_not_found})
  defp refuse(conn, error), do: AuthErrors.send_error(conn, @scope, error)
end
