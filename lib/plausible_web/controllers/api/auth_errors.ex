defmodule PlausibleWeb.Api.AuthErrors do
  @moduledoc """
  Error responses of the Stats and Sites APIs when a request is refused
  before reaching the operation. `requested_scope` picks the wording.
  """

  alias PlausibleWeb.Api.Helpers, as: H

  @access_denied_errors [:invalid_api_key, :site_not_found, :insufficient_scope]

  def send_error(conn, requested_scope, error) do
    error |> elem(1) |> Plausible.OpenTelemetry.add_error_attribute()
    render_error(conn, requested_scope, error)
  end

  defp render_error(conn, _, {:error, :unavailable_for_consolidated_view}) do
    H.bad_request(
      conn,
      "This operation is unavailable for a consolidated view"
    )
  end

  defp render_error(conn, _, {:error, :missing_api_key}) do
    H.unauthorized(
      conn,
      "Missing API key. Please use a valid Plausible API key as a Bearer Token."
    )
  end

  defp render_error(conn, "stats:read:" <> _, {:error, code})
       when code in @access_denied_errors do
    H.unauthorized(
      conn,
      "Invalid API key or site ID. Please make sure you're using a valid API key with access to the site you've requested."
    )
  end

  defp render_error(conn, _, {:error, code}) when code in @access_denied_errors do
    H.unauthorized(
      conn,
      "Invalid API key. Please make sure you're using a valid API key with access to the resource you've requested."
    )
  end

  defp render_error(conn, _, {:error, :rate_limit_hourly, %{limit: limit}}) do
    H.too_many_requests(
      conn,
      "Too many API requests. The limit is #{limit} per hour. Please contact us to request more capacity."
    )
  end

  defp render_error(
         conn,
         _,
         {:error, :rate_limit_burst, %{limit: limit, within_seconds: within_seconds}}
       ) do
    H.too_many_requests(
      conn,
      "Too many API requests in a short period of time. The limit is #{limit} per #{within_seconds} seconds. Please throttle your requests."
    )
  end

  defp render_error(conn, _, {:error, :missing_site_id}) do
    H.bad_request(
      conn,
      "Missing site ID. Please provide the required site_id parameter with your request."
    )
  end

  defp render_error(conn, scope, {:error, :upgrade_required}) do
    feature =
      case scope do
        "sites:provision:" <> _ ->
          Plausible.Billing.Feature.SitesAPI

        _ ->
          Plausible.Billing.Feature.StatsAPI
      end

    feature_payment_error(conn, feature)
  end

  defp render_error(conn, _, {:error, :site_locked}) do
    H.payment_required(
      conn,
      "This Plausible site is locked due to missing active subscription. In order to access it, the site owner should subscribe to a suitable plan"
    )
  end

  defp feature_payment_error(conn, feature) do
    feature_name = feature.display_name()

    H.payment_required(
      conn,
      "The account that owns this API key does not have access to #{feature_name}. Please make sure you're using the API key of a subscriber account and that the subscription plan includes #{feature_name}"
    )
  end
end
