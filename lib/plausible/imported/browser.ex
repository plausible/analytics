defmodule Plausible.Imported.Browser do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  schema "imported_browsers" do
    field :site_id, Plausible.Ecto.UInt64
    field :import_id, Plausible.Ecto.UInt64
    field :date, :date
    field :browser, :string
    field :browser_version, :string
    field :visitors, Plausible.Ecto.UInt64
    field :visits, Plausible.Ecto.UInt64
    field :visit_duration, Plausible.Ecto.UInt64
    field :pageviews, Plausible.Ecto.UInt64
    field :bounces, :integer
  end
end
