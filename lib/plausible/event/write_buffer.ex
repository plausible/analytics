defmodule Plausible.Event.WriteBuffer do
  @moduledoc """
  Buffers events and appends them to `events_v2_raw` with `COPY`.
  """

  alias Plausible.Ingestion.Copy
  alias Plausible.ClickhouseEventV2

  @table "events_v2_raw"

  @fields ClickhouseEventV2.__schema__(:fields) -- [:interactive?]

  # Columns that are NOT NULL in Postgres, with the value ClickHouse would have
  # stored for a missing value.
  @defaults %{
    scroll_depth: 0,
    engagement_time: 0,
    city_geoname_id: 0,
    "meta.key": [],
    "meta.value": []
  }
  @nullable [:revenue_source_amount, :revenue_reporting_amount]
  @meta [:"meta.key", :"meta.value"]
  @uint64 [:site_id, :user_id, :session_id]

  def child_spec(opts) do
    opts = Keyword.merge(opts, name: __MODULE__, flush: &write/1)
    Plausible.Ingestion.WriteBuffer.child_spec(opts)
  end

  def insert(event) do
    :ok = Plausible.Ingestion.WriteBuffer.insert(__MODULE__, [encode(event)])
    {:ok, event}
  end

  def flush do
    Plausible.Ingestion.WriteBuffer.flush(__MODULE__)
  end

  @doc false
  def fields, do: @fields

  @doc false
  def write(encoded_rows) do
    {:ok, :ok} =
      Plausible.IngestRepo.transaction(
        fn -> Copy.copy!(Plausible.IngestRepo, @table, @fields, encoded_rows) end,
        timeout: :infinity
      )

    :ok
  end

  @doc "Encodes an event as a COPY line for `events_v2_raw`."
  def encode(event) do
    event = Map.put(event, :acquisition_channel, acquisition_channel(event))

    @fields
    |> Enum.map(&column_value(event, &1))
    |> Copy.encode_row()
  end

  defp column_value(event, field) do
    case Map.get(event, field) do
      nil when field in @nullable -> nil
      # Events without custom props (the vast majority) store NULL instead of
      # an empty array; the events_v2 view reads NULL back as `{}`.
      empty when field in @meta and empty in [nil, []] -> nil
      nil -> Map.get(@defaults, field, "")
      value when field in @uint64 -> Plausible.Ecto.UInt64.to_signed(value)
      value -> value
    end
  end

  @doc false
  def acquisition_channel(row) do
    Plausible.Ingestion.AcquisitionChannel.get(
      Map.get(row, :referrer_source),
      Map.get(row, :utm_medium),
      Map.get(row, :utm_campaign),
      Map.get(row, :utm_source),
      Map.get(row, :click_id_param)
    )
  end
end
