defmodule Plausible.Imported.CustomEvent do
  @moduledoc false
  use Ecto.Schema

  @primary_key false
  schema "imported_custom_events" do
    field :site_id, Plausible.Ecto.UInt64
    field :import_id, Plausible.Ecto.UInt64
    field :date, :date
    field :name, :string
    field :link_url, :string
    field :path, :string
    field :visitors, Plausible.Ecto.UInt64
    field :events, Plausible.Ecto.UInt64
  end
end
