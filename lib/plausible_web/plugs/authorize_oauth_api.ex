defmodule PlausibleWeb.Plugs.AuthorizeOAuthAPI do
  @moduledoc """
  Plug for authorizing requests that carry an OAuth 2.1 Bearer access token.

  Modeled on `PlausibleWeb.Plugs.AuthorizePublicAPI`.

  Checks that the token belongs to a live grant for `resource`, and assigns
  `:access`, a `Plausible.Auth.Access` started with the grant's user, scopes
  and team. It does not load the team. That's for
  `Plausible.Auth.Access.put_team/2`. The grant is marked as used only once
  that passes too.

  A failure answers `401` with a
  [`WWW-Authenticate` header](https://datatracker.ietf.org/doc/html/draft-ietf-oauth-v2-1#name-the-www-authenticate-respon)
  pointing at the Protected Resource Metadata document, which is how a client
  discovers which authorization server to use.
  """

  import Plug.Conn

  alias Plausible.Auth.Access
  alias Plausible.OAuth
  alias Plausible.OAuth.ProtectedResources
  alias PlausibleWeb.Api.Helpers, as: H
  use PlausibleWeb.VerifiedRoutes

  def init(opts), do: opts

  def call(conn, opts) do
    resource = Keyword.fetch!(opts, :resource)

    with {:ok, raw_token} <- get_bearer_token(conn),
         {:ok, grant} <- OAuth.find_access_token(raw_token, resource) do
      Plausible.OpenTelemetry.add_credential_attributes(grant)

      assign(conn, :access, Access.new(grant, grant.user, grant.scopes, grant.team_id))
    else
      {:error, :missing_token} ->
        Plausible.OpenTelemetry.add_error_attribute(:missing_api_key)

        conn
        |> put_resp_header("www-authenticate", challenge(resource))
        |> H.unauthorized("unauthorized")

      {:error, :invalid_token} ->
        invalid_token(conn, resource)
    end
  end

  @doc """
  Halts with `401 invalid_token`. Also used when the grant's user can no
  longer act in its team.
  """
  @spec invalid_token(Plug.Conn.t(), ProtectedResources.t()) :: Plug.Conn.t()
  def invalid_token(conn, resource) do
    Plausible.OpenTelemetry.add_error_attribute(:invalid_api_key)

    conn
    |> put_resp_header("www-authenticate", challenge(resource) <> ~s(, error="invalid_token"))
    |> H.unauthorized("invalid_token")
  end

  defp get_bearer_token(conn) do
    case List.first(get_req_header(conn, "authorization")) do
      "Bearer " <> token -> {:ok, String.trim(token)}
      _ -> {:error, :missing_token}
    end
  end

  @doc """
  Builds the `WWW-Authenticate` challenge for a request refused because its token
  does not carry `scope`. See [runtime insufficient scope errors](https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization#runtime-insufficient-scope-errors).

  ## Examples
      iex> challenge(Plausible.OAuth.ProtectedResources.mcp(), "sites:read:*")
      ~s(Bearer resource_metadata="http://localhost:8000/.well-known/oauth-protected-resource/mcp", scope="sites:read:*", error="insufficient_scope")
  """
  @spec challenge(ProtectedResources.t(), String.t()) :: String.t()
  def challenge(resource, scope),
    do: challenge(resource) <> ~s(, scope="#{scope}", error="insufficient_scope")

  defp challenge(resource),
    do: ~s(Bearer resource_metadata="#{resource_metadata_url(resource)}")

  defp resource_metadata_url(resource) do
    "#{PlausibleWeb.Endpoint.url()}/.well-known/oauth-protected-resource" <>
      resource.resource_path
  end
end
