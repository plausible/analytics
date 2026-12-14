defmodule Plausible.Imported.Page do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  schema "imported_pages" do
    field :site_id, Plausible.Ecto.UInt64
    field :import_id, Plausible.Ecto.UInt64
    field :date, :date
    field :hostname, :string
    field :page, :string
    field :visits, Plausible.Ecto.UInt64
    field :visitors, Plausible.Ecto.UInt64
    field :pageviews, Plausible.Ecto.UInt64
    field :exits, Plausible.Ecto.UInt64
    field :total_scroll_depth, Plausible.Ecto.UInt64
    field :total_scroll_depth_visits, Plausible.Ecto.UInt64
    field :total_time_on_page, Plausible.Ecto.UInt64
    field :total_time_on_page_visits, Plausible.Ecto.UInt64
  end
end
