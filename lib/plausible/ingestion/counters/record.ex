defmodule Plausible.Ingestion.Counters.Record do
  @moduledoc """
  Clickhouse schema for storing ingest counter metrics
  """
  use Ecto.Schema

  @type t() :: %__MODULE__{}

  @primary_key false
  schema "ingest_counters" do
    field :event_timebucket, :utc_datetime
    field :site_id, Plausible.Ecto.UInt64
    field :domain, :string
    field :metric, :string
    field :value, Plausible.Ecto.UInt64
    field :tracker_script_version, :integer
  end
end
