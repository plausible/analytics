defmodule Plausible.Session.WriteBuffer do
  @moduledoc """
  Buffers session updates and upserts them into `sessions_v2_raw`.

  Upstream (ClickHouse, VersionedCollapsingMergeTree) writes a cancelling
  `sign = -1` copy of the previous session state plus a `sign = 1` copy of the
  new state on every event. Postgres keeps exactly one row per session instead:
  `sign = -1` rows are skipped, each batch keeps only the latest state of every
  session, and that state is upserted (COPY into a temporary table, then
  `INSERT ... ON CONFLICT DO UPDATE`).
  """

  alias Plausible.Ingestion.Copy
  alias Plausible.ClickhouseSessionV2

  @table "sessions_v2_raw"
  @meta [:"entry_meta.key", :"entry_meta.value"]
  @staging "sessions_v2_staging"

  @fields ClickhouseSessionV2.__schema__(:fields)
  @key [:site_id, :session_id, :start]

  @defaults %{
    duration: 0,
    pageviews: 0,
    events: 0,
    city_geoname_id: 0,
    sign: 1,
    is_bounce: 0,
    "entry_meta.key": [],
    "entry_meta.value": []
  }
  @uint64 [:site_id, :user_id, :session_id]

  def child_spec(opts) do
    opts = Keyword.merge(opts, name: __MODULE__, flush: &write/1)
    Plausible.Ingestion.WriteBuffer.child_spec(opts)
  end

  def insert(sessions) do
    rows =
      for %{sign: sign} = session <- sessions, sign != -1 do
        {{session.site_id, session.session_id}, session.events || 0, encode(session)}
      end

    :ok = Plausible.Ingestion.WriteBuffer.insert(__MODULE__, rows)
    {:ok, sessions}
  end

  def flush do
    Plausible.Ingestion.WriteBuffer.flush(__MODULE__)
  end

  @doc false
  def write(rows) do
    # Keep only the latest state of each session (the one with most events;
    # later rows win ties).
    latest =
      rows
      |> Enum.reduce(%{}, fn {key, events, encoded}, acc ->
        case acc do
          %{^key => {prev_events, _}} when prev_events > events -> acc
          _ -> Map.put(acc, key, {events, encoded})
        end
      end)
      |> Enum.map(fn {_key, {_events, encoded}} -> encoded end)

    {:ok, _} =
      Plausible.IngestRepo.transaction(
        fn ->
          Plausible.IngestRepo.query!("""
          CREATE TEMPORARY TABLE IF NOT EXISTS #{@staging}
          (LIKE #{@table} INCLUDING DEFAULTS) ON COMMIT DELETE ROWS
          """)

          :ok = Copy.copy!(Plausible.IngestRepo, @staging, @fields, latest)
          Plausible.IngestRepo.query!(upsert_sql())
        end,
        timeout: :infinity
      )

    :ok
  end

  @columns Enum.map_join(@fields, ", ", &IO.iodata_to_binary(Copy.quote_name(&1)))
  @updates (@fields -- @key)
           |> Enum.map_join(",\n  ", fn field ->
             name = IO.iodata_to_binary(Copy.quote_name(field))
             "#{name} = EXCLUDED.#{name}"
           end)

  defp upsert_sql do
    """
    INSERT INTO #{@table} AS s (#{@columns})
    SELECT #{@columns} FROM #{@staging}
    ON CONFLICT (site_id, session_id, start) DO UPDATE SET
      #{@updates}
    WHERE s.events <= EXCLUDED.events
    """
  end

  @doc "Encodes a session as a COPY line for `sessions_v2_raw`."
  def encode(session) do
    session =
      Map.put(session, :acquisition_channel, Plausible.Event.WriteBuffer.acquisition_channel(session))

    @fields
    |> Enum.map(&column_value(session, &1))
    |> Copy.encode_row()
  end

  defp column_value(session, :is_bounce) do
    {:ok, value} = ClickhouseSessionV2.BoolUInt8.dump(Map.get(session, :is_bounce))
    value
  end

  defp column_value(session, field) do
    case Map.get(session, field) do
      # Sessions without entry props store NULL instead of an empty array; the
      # sessions_v2 view reads NULL back as `{}`.
      empty when field in @meta and empty in [nil, []] -> nil
      nil -> Map.get(@defaults, field, "")
      value when field in @uint64 -> Plausible.Ecto.UInt64.to_signed(value)
      value -> value
    end
  end
end
