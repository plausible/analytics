defmodule Plausible.ClickhouseEventV2 do
  @moduledoc """
  Event schema for when NumericIDs migration is complete
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key false
  schema "events_v2" do
    field :name, :string
    field :site_id, Plausible.Ecto.UInt64
    field :hostname, :string
    field :pathname, :string
    field :user_id, Plausible.Ecto.UInt64
    field :session_id, Plausible.Ecto.UInt64
    field :timestamp, :naive_datetime

    field :"meta.key", {:array, :string}
    field :"meta.value", {:array, :string}
    field :scroll_depth, :integer
    field :engagement_time, :integer

    field :revenue_source_amount, :decimal
    field :revenue_source_currency, :string
    field :revenue_reporting_amount, :decimal
    field :revenue_reporting_currency, :string

    # Session attributes
    field :referrer, :string
    field :referrer_source, :string
    field :click_id_param, :string
    field :utm_medium, :string
    field :utm_source, :string
    field :utm_campaign, :string
    field :utm_content, :string
    field :utm_term, :string

    field :country_code, :string
    field :subdivision1_code, :string
    field :subdivision2_code, :string
    field :city_geoname_id, :integer

    field :screen_size, :string
    field :operating_system, :string
    field :operating_system_version, :string
    field :browser, :string
    field :browser_version, :string

    field :acquisition_channel, :string

    # Virtual field used during event processing
    field :interactive?, :boolean, default: true, virtual: true, writable: :never
  end

  def new(attrs) do
    %__MODULE__{}
    |> cast(
      attrs,
      [
        :name,
        :site_id,
        :hostname,
        :pathname,
        :user_id,
        :timestamp,
        :"meta.key",
        :"meta.value",
        :scroll_depth,
        :engagement_time,
        :revenue_source_amount,
        :revenue_source_currency,
        :revenue_reporting_amount,
        :revenue_reporting_currency
      ]
    )
    |> validate_required([:name, :site_id, :hostname, :pathname, :user_id, :timestamp])
  end

  @session_properties [
    :session_id,
    :user_id,
    :referrer,
    :referrer_source,
    :click_id_param,
    :utm_medium,
    :utm_source,
    :utm_campaign,
    :utm_content,
    :utm_term,
    :country_code,
    :subdivision1_code,
    :subdivision2_code,
    :city_geoname_id,
    :screen_size,
    :operating_system,
    :operating_system_version,
    :browser,
    :browser_version
  ]

  def merge_session(%__MODULE__{} = event, session) do
    Map.merge(event, Map.take(session, @session_properties))
  end
end
