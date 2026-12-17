defmodule PlausibleWeb.Plugs.AuthenticateAPIKey do
  @moduledoc """
  Assigns `:credential_context`, a `Plausible.Auth.CredentialContext` for
  the API key in the `Authorization` header. The team and site are resolved
  later, by the operation.

  `:scope` picks the wording of the error responses.
  """

  import Plug.Conn

  alias Plausible.Auth
  alias Plausible.Auth.CredentialContext
  alias PlausibleWeb.Api.AuthErrors

  # Every API key can use these, on top of its own scopes.
  @implicit_scopes ["stats:read:*", "sites:read:*"]

  def init(opts), do: Keyword.fetch!(opts, :scope)

  def call(conn, scope) do
    if tool = conn.assigns[:tool] do
      Plausible.OpenTelemetry.add_tool_attribute(tool)
    end

    with {:ok, token} <- get_bearer_token(conn),
         {:ok, %{api_key: api_key}} <- Auth.find_api_key(token) do
      Plausible.OpenTelemetry.add_credential_attributes(api_key)
      scopes = Enum.uniq(api_key.scopes ++ @implicit_scopes)

      assign(
        conn,
        :credential_context,
        CredentialContext.new(api_key, api_key.user, scopes, api_key.team_id)
      )
    else
      error -> AuthErrors.send_error(conn, scope, error)
    end
  end

  defp get_bearer_token(conn) do
    case List.first(get_req_header(conn, "authorization")) do
      "Bearer " <> token -> {:ok, String.trim(token)}
      _ -> {:error, :missing_api_key}
    end
  end
end
