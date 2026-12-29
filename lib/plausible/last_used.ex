defmodule Plausible.LastUsed do
  @moduledoc """
  An Ecto type for the `last_used_at` field of a credential, like an OAuth
  grant or a Plugins API token. The database column is a `:naive_datetime`.

      field :last_used_at, Plausible.LastUsed,
        precision: :timer.minutes(5),
        recorded_since: ~N[2023-10-19 00:00:00]

  Options:

    * `:precision` - required. The time in milliseconds that the recorded use
      can be behind the real last use. See `touch/2`.
    * `:recorded_since` - optional. When the field was added to a schema that
      already had credentials. It is compared with the `inserted_at` field of
      the credential. See `last_use/1`.
  """

  use Ecto.ParameterizedType

  alias Plausible.Repo

  @impl true
  def init(opts) do
    precision = Keyword.fetch!(opts, :precision)
    recorded_since = Keyword.get(opts, :recorded_since)

    unless is_integer(precision) and precision > 0 do
      raise ArgumentError,
            "precision must be a positive integer of milliseconds, got: #{inspect(precision)}"
    end

    unless is_nil(recorded_since) or is_struct(recorded_since, NaiveDateTime) do
      raise ArgumentError,
            "recorded_since must be a NaiveDateTime, got: #{inspect(recorded_since)}"
    end

    %{precision: precision, recorded_since: recorded_since}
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
  Returns the `:precision` of the credential's `last_used_at` field, in
  milliseconds.
  """
  @spec precision(Ecto.Schema.t()) :: pos_integer()
  def precision(credential), do: params(credential).precision

  @doc """
  Returns the last recorded use of the credential. When there is no recorded
  use, it returns either `:unknown` or `:never`.
  """
  @spec last_use(Ecto.Schema.t()) :: NaiveDateTime.t() | :never | :unknown
  def last_use(%{last_used_at: %NaiveDateTime{} = last_used_at}), do: last_used_at

  def last_use(%{last_used_at: nil, inserted_at: inserted_at} = credential) do
    recorded_since = params(credential).recorded_since

    if recorded_since && NaiveDateTime.before?(inserted_at, recorded_since),
      do: :unknown,
      else: :never
  end

  @doc """
  Returns true when a use of the credential at `now` must be recorded: when
  there is no recorded use, or when the recorded use is at least `:precision`
  older than `now`.
  """
  @spec touch_due?(Ecto.Schema.t(), NaiveDateTime.t()) :: boolean()
  def touch_due?(
        %{last_used_at: last_used_at} = credential,
        now \\ NaiveDateTime.utc_now(:second)
      ) do
    is_nil(last_used_at) or
      NaiveDateTime.diff(now, last_used_at, :millisecond) >= precision(credential)
  end

  @doc """
  Records a use of the credential at `now` and returns the credential.

  Writes to the database only when `touch_due?/2` is true.
  """
  @spec touch(struct, NaiveDateTime.t()) :: struct when struct: Ecto.Schema.t()
  def touch(struct, now \\ NaiveDateTime.utc_now(:second)) do
    if touch_due?(struct, now) do
      struct
      |> Ecto.Changeset.change(last_used_at: now)
      |> Repo.update!(allow_stale: true)
    else
      struct
    end
  end

  defp params(%schema{}) do
    {:parameterized, {__MODULE__, params}} = schema.__schema__(:type, :last_used_at)
    params
  end
end
