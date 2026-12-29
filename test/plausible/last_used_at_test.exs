defmodule Plausible.LastUsedAtTest do
  use Plausible.DataCase, async: true

  alias Plausible.LastUsedAt
  alias Plausible.Plugins.API.Tokens

  defmodule Record do
    use Ecto.Schema

    @primary_key {:id, :binary_id, autogenerate: true}
    schema "plugins_api_tokens" do
      timestamps()

      field :last_used_at, LastUsedAt,
        recording_interval: :timer.minutes(5),
        recorded_since: ~N[2023-10-19 00:00:00]
    end
  end

  defmodule AlwaysRecorded do
    use Ecto.Schema

    embedded_schema do
      timestamps()

      field :last_used_at, LastUsedAt, recording_interval: :timer.minutes(5)
    end
  end

  describe "should_record_use?/2" do
    test "is true when there is no recorded use" do
      assert LastUsedAt.should_record_use?(%AlwaysRecorded{last_used_at: nil})
    end

    test "is false when the recorded use is less than the recording interval old" do
      last_used_at = NaiveDateTime.utc_now(:second)
      now = NaiveDateTime.shift(last_used_at, minute: 4, second: 59)

      refute LastUsedAt.should_record_use?(%AlwaysRecorded{last_used_at: last_used_at}, now)
    end

    test "is true when the recorded use is the recording interval old" do
      last_used_at = NaiveDateTime.utc_now(:second)
      now = NaiveDateTime.shift(last_used_at, minute: 5)

      assert LastUsedAt.should_record_use?(%AlwaysRecorded{last_used_at: last_used_at}, now)
    end
  end

  describe "record_use!/2" do
    setup do
      {:ok, token, _raw} = Tokens.create(insert(:site), "My test token")
      {:ok, record: Repo.get!(Record, token.id)}
    end

    test "records the first use and returns the record", %{record: record} do
      now = NaiveDateTime.utc_now(:second)

      assert %Record{last_used_at: ^now} = LastUsedAt.record_use!(record, now)
      assert %Record{last_used_at: ^now} = Repo.reload!(record)
    end

    test "keeps a recorded use that is less than the recording interval old", %{record: record} do
      first_use = NaiveDateTime.utc_now(:second)
      record = LastUsedAt.record_use!(record, first_use)

      LastUsedAt.record_use!(record, NaiveDateTime.shift(first_use, minute: 4, second: 59))

      assert %Record{last_used_at: ^first_use} = Repo.reload!(record)
    end

    test "records a use when the recorded use is the recording interval old", %{record: record} do
      first_use = NaiveDateTime.utc_now(:second)
      record = LastUsedAt.record_use!(record, first_use)
      later_use = NaiveDateTime.shift(first_use, minute: 5)

      LastUsedAt.record_use!(record, later_use)

      assert %Record{last_used_at: ^later_use} = Repo.reload!(record)
    end

    test "does nothing when the record was deleted", %{record: record} do
      Repo.delete!(record)

      assert %Record{} = LastUsedAt.record_use!(record)
      refute Repo.reload(record)
    end
  end

  describe "last_use/1" do
    test "is the recorded use" do
      last_used_at = NaiveDateTime.utc_now(:second)

      assert LastUsedAt.last_use(%Record{last_used_at: last_used_at}) == last_used_at
    end

    test "is :never for a record created when recording started" do
      record = %Record{last_used_at: nil, inserted_at: ~N[2023-10-19 00:00:00]}

      assert LastUsedAt.last_use(record) == :never
    end

    test "is :unknown for a record created before recording started" do
      record = %Record{last_used_at: nil, inserted_at: ~N[2023-10-18 23:59:59]}

      assert LastUsedAt.last_use(record) == :unknown
    end

    test "is :never for an always-recorded record" do
      record = %AlwaysRecorded{
        last_used_at: nil,
        inserted_at: ~N[2000-01-01 00:00:00]
      }

      assert LastUsedAt.last_use(record) == :never
    end
  end

  describe "recording_interval/1" do
    test "is the recording interval of the field" do
      assert LastUsedAt.recording_interval(%Record{}) == :timer.minutes(5)
    end
  end

  describe "field options" do
    for recording_interval <- [nil, 0, -1000, 5.0] do
      test "reject a recording interval of #{inspect(recording_interval)}" do
        assert_raise ArgumentError, ~r/recording_interval must be/, fn ->
          Ecto.ParameterizedType.init(LastUsedAt, recording_interval: unquote(recording_interval))
        end
      end
    end

    test "require a recording interval" do
      assert_raise KeyError, fn -> Ecto.ParameterizedType.init(LastUsedAt, []) end
    end

    for recorded_since <- [~D[2023-10-19], "2023-10-19 00:00:00"] do
      test "reject a recording start of #{inspect(recorded_since)}" do
        assert_raise ArgumentError, ~r/recorded_since must be/, fn ->
          Ecto.ParameterizedType.init(LastUsedAt,
            recording_interval: :timer.minutes(5),
            recorded_since: unquote(Macro.escape(recorded_since))
          )
        end
      end
    end
  end
end
