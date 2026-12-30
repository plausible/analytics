defmodule Plausible.LastUsedAt do
  @moduledoc """
  An Ecto type for the `last_used_at` field of a record, like an OAuth grant,
  a Plugins API token or a user session. The database column is a
  `:naive_datetime`.

      field :last_used_at, Plausible.LastUsedAt,
        recording_interval: :timer.minutes(5),
        recorded_since: ~N[2023-10-19 00:00:00]

  Options:

    * `:recording_interval` - required. The minimum time in milliseconds
      between two recorded uses. See `record_use!/2`.
    * `:recorded_since` - optional. When the field was added to a schema that
      already had records. It is compared with the `inserted_at` field of the
      record. See `last_use/1`.
  """

  use Ecto.ParameterizedType

  alias Plausible.Repo

  @impl true
  def init(opts) do
    recording_interval = Keyword.fetch!(opts, :recording_interval)
    recorded_since = Keyword.get(opts, :recorded_since)

    unless is_integer(recording_interval) and recording_interval > 0 do
      raise ArgumentError,
            "recording_interval must be a positive integer of milliseconds, got: #{inspect(recording_interval)}"
    end

    unless is_nil(recorded_since) or is_struct(recorded_since, NaiveDateTime) do
      raise ArgumentError,
            "recorded_since must be a NaiveDateTime, got: #{inspect(recorded_since)}"
    end

    %{recording_interval: recording_interval, recorded_since: recorded_since}
  end

  @impl true
  def type(_params), do: :naive_datetime

  @impl true
  def cast(value, _params), do: Ecto.Type.cast(:naive_datetime, value)

  @impl true
  def load(value, _loader, _params), do: Ecto.Type.load(:naive_datetime, value)

  @impl true
  def dump(value, _dumper, _params), do: Ecto.Type.dump(:naive_datetime, value)

  @doc """
  Returns the `:recording_interval` of the record's `last_used_at` field, in
  milliseconds.
  """
  @spec recording_interval(Ecto.Schema.t()) :: pos_integer()
  def recording_interval(record), do: params(record).recording_interval

  @doc """
  Returns the last recorded use of the record. When there is no recorded use,
  it returns either `:unknown` or `:never`.
  """
  @spec last_use(Ecto.Schema.t()) :: NaiveDateTime.t() | :never | :unknown
  def last_use(%{last_used_at: %NaiveDateTime{} = last_used_at}), do: last_used_at

  def last_use(%{last_used_at: nil, inserted_at: inserted_at} = record) do
    recorded_since = params(record).recorded_since

    if recorded_since && NaiveDateTime.before?(inserted_at, recorded_since),
      do: :unknown,
      else: :never
  end

  @doc """
  Returns true when a use of the record at `now` must be recorded: when there
  is no recorded use, or when the recorded use is at least
  `:recording_interval` older than `now`.
  """
  @spec should_record_use?(Ecto.Schema.t(), NaiveDateTime.t()) :: boolean()
  def should_record_use?(
        %{last_used_at: last_used_at} = record,
        now \\ NaiveDateTime.utc_now(:second)
      ) do
    is_nil(last_used_at) or
      NaiveDateTime.diff(now, last_used_at, :millisecond) >= recording_interval(record)
  end

  @doc """
  Checks with `should_record_use?/2` whether a new `last_used_at`
  should be recorded. If so, updates and returns the record. Otherwise,
  returns the record unchanged.
  """
  @spec record_use!(record, NaiveDateTime.t()) :: record when record: Ecto.Schema.t()
  def record_use!(record, now \\ NaiveDateTime.utc_now(:second)) do
    if should_record_use?(record, now) do
      record
      |> Ecto.Changeset.change(last_used_at: now)
      |> Repo.update!(allow_stale: true)
    else
      record
    end
  end

  defp params(%schema{}) do
    {:parameterized, {__MODULE__, params}} = schema.__schema__(:type, :last_used_at)
    params
  end
end
