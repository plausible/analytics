defmodule Plausible.Ingestion.AcquisitionChannel do
  @moduledoc """
  Computes the `acquisition_channel` column stored with events and sessions.

  Upstream CE computes this column inside ClickHouse (a materialized column
  using the SQL functions in `priv/data_migrations/AcquisitionChannel`). This
  fork has no ClickHouse, so the same rules, in the same order, are applied
  in Elixir when rows are written. Note the order differs slightly from
  `Plausible.Ingestion.Acquisition.get_channel/5` (e.g. Display is checked
  before Paid Search), which is why this is a separate module.
  """

  alias Plausible.Ingestion.{Acquisition, Source}

  @source_categories Acquisition.source_categories()
  @paid_sources MapSet.new(Source.paid_sources())

  @type value() :: String.t() | nil
  @spec get(value(), value(), value(), value(), value()) :: String.t()
  def get(referrer_source, utm_medium, utm_campaign, utm_source, click_id_param) do
    lowered(
      String.downcase(referrer_source || ""),
      String.downcase(utm_medium || ""),
      String.downcase(utm_campaign || ""),
      String.downcase(utm_source || ""),
      click_id_param || ""
    )
  end

  defp lowered(source, medium, campaign, utm_source, click_id) do
    cond do
      String.contains?(campaign, "cross-network") -> "Cross-network"
      display?(medium) -> "Display"
      paid_shopping?(source, medium, campaign) -> "Paid Shopping"
      paid_search?(source, medium, utm_source, click_id) -> "Paid Search"
      paid_in_category?("SOURCE_CATEGORY_SOCIAL", source, medium, utm_source) -> "Paid Social"
      paid_in_category?("SOURCE_CATEGORY_VIDEO", source, medium, utm_source) -> "Paid Video"
      paid_medium?(medium) -> "Paid Other"
      organic_shopping?(source, campaign) -> "Organic Shopping"
      organic_social?(source, medium) -> "Organic Social"
      organic_video?(source, medium) -> "Organic Video"
      category?(source, "SOURCE_CATEGORY_SEARCH") -> "Organic Search"
      email?(source, utm_source, medium) -> "Email"
      medium == "affiliate" -> "Affiliates"
      medium == "audio" -> "Audio"
      utm_source == "sms" -> "SMS"
      medium == "sms" -> "SMS"
      mobile_push_notifications?(medium, source) -> "Mobile Push Notifications"
      referral?(medium, source) -> "Referral"
      true -> "Direct"
    end
  end

  defp category?(source, category), do: Map.get(@source_categories, source, "") == category

  defp paid_source?(utm_source), do: MapSet.member?(@paid_sources, utm_source)

  defp paid_medium?(medium), do: Regex.match?(~r/^(.*cp.*|ppc|retargeting|paid.*)$/, medium)

  defp shopping_campaign?(campaign),
    do: Regex.match?(~r/^(.*(([^a-df-z]|^)shop|shopping).*)$/, campaign)

  defp display?(medium), do: medium in ["display", "banner", "expandable", "interstitial", "cpm"]

  defp paid_shopping?(source, medium, campaign) do
    paid_medium?(medium) and
      (category?(source, "SOURCE_CATEGORY_SHOPPING") or shopping_campaign?(campaign))
  end

  defp paid_search?(source, medium, utm_source, click_id) do
    paid_in_category?("SOURCE_CATEGORY_SEARCH", source, medium, utm_source) or
      (source == "google" and click_id == "gclid") or
      (source == "bing" and click_id == "msclkid")
  end

  defp paid_in_category?(category, source, medium, utm_source) do
    category?(source, category) and (paid_medium?(medium) or paid_source?(utm_source))
  end

  defp organic_shopping?(source, campaign) do
    category?(source, "SOURCE_CATEGORY_SHOPPING") or shopping_campaign?(campaign)
  end

  defp organic_social?(source, medium) do
    category?(source, "SOURCE_CATEGORY_SOCIAL") or
      medium in [
        "social",
        "social-network",
        "social-media",
        "sm",
        "social network",
        "social media"
      ]
  end

  defp organic_video?(source, medium) do
    category?(source, "SOURCE_CATEGORY_VIDEO") or String.contains?(medium, "video")
  end

  defp email?(source, utm_source, medium) do
    category?(source, "SOURCE_CATEGORY_EMAIL") or contains_email?(utm_source) or
      contains_email?(medium)
  end

  defp contains_email?(value), do: Regex.match?(~r/e[-_ ]?mail|newsletter/, value)

  defp mobile_push_notifications?(medium, source) do
    String.ends_with?(medium, "push") or String.contains?(medium, ["mobile", "notification"]) or
      source == "firebase"
  end

  defp referral?(medium, source) do
    medium in ["referral", "app", "link"] or source != ""
  end
end
