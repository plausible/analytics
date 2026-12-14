defmodule Plausible.Imported.Source do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  schema "imported_sources" do
    field :site_id, Plausible.Ecto.UInt64
    field :import_id, Plausible.Ecto.UInt64
    field :date, :date
    field :source, :string
    field :channel, :string
    field :referrer, :string
    field :utm_source, :string
    field :utm_medium, :string
    field :utm_campaign, :string
    field :utm_content, :string
    field :utm_term, :string
    field :visitors, Plausible.Ecto.UInt64
    field :visits, Plausible.Ecto.UInt64
    field :visit_duration, Plausible.Ecto.UInt64
    field :pageviews, Plausible.Ecto.UInt64
    field :bounces, :integer
  end
end
