defmodule Plausible.LastUsedTest do
  use Plausible.DataCase, async: true

  alias Plausible.LastUsed
  alias Plausible.Plugins.API.Tokens

  defmodule Credential do
    use Ecto.Schema

    @primary_key {:id, :binary_id, autogenerate: true}
    schema "plugins_api_tokens" do
      timestamps()

      field :last_used_at, LastUsed,
        precision: :timer.minutes(5),
        recorded_since: ~N[2023-10-19 00:00:00]
    end
  end

  defmodule AlwaysRecordedCredential do
    use Ecto.Schema

    embedded_schema do
      timestamps()

      field :last_used_at, LastUsed, precision: :timer.minutes(5)
    end
  end

  describe "touch_due?/2" do
    test "is true when there is no recorded use" do
      assert LastUsed.touch_due?(%AlwaysRecordedCredential{last_used_at: nil})
    end

    test "is false when the recorded use is less than the precision old" do
      last_used_at = NaiveDateTime.utc_now(:second)
      now = NaiveDateTime.shift(last_used_at, minute: 4, second: 59)

      refute LastUsed.touch_due?(%AlwaysRecordedCredential{last_used_at: last_used_at}, now)
    end

    test "is true when the recorded use is the precision old" do
      last_used_at = NaiveDateTime.utc_now(:second)
      now = NaiveDateTime.shift(last_used_at, minute: 5)

      assert LastUsed.touch_due?(%AlwaysRecordedCredential{last_used_at: last_used_at}, now)
    end
  end

  describe "touch/2" do
    setup do
      {:ok, token, _raw} = Tokens.create(insert(:site), "My test token")
      {:ok, credential: Repo.get!(Credential, token.id)}
    end

    test "records the first use and returns the credential", %{credential: credential} do
      now = NaiveDateTime.utc_now(:second)

      assert %Credential{last_used_at: ^now} = LastUsed.touch(credential, now)
      assert %Credential{last_used_at: ^now} = Repo.reload!(credential)
    end

    test "keeps a recorded use that is less than the precision old", %{credential: credential} do
      first_use = NaiveDateTime.utc_now(:second)
      credential = LastUsed.touch(credential, first_use)

      LastUsed.touch(credential, NaiveDateTime.shift(first_use, minute: 4, second: 59))

      assert %Credential{last_used_at: ^first_use} = Repo.reload!(credential)
    end

    test "records a use when the recorded use is the precision old", %{credential: credential} do
      first_use = NaiveDateTime.utc_now(:second)
      credential = LastUsed.touch(credential, first_use)
      later_use = NaiveDateTime.shift(first_use, minute: 5)

      LastUsed.touch(credential, later_use)

      assert %Credential{last_used_at: ^later_use} = Repo.reload!(credential)
    end

    test "does nothing when the credential was deleted", %{credential: credential} do
      Repo.delete!(credential)

      assert %Credential{} = LastUsed.touch(credential)
      refute Repo.reload(credential)
    end
  end

  describe "last_use/1" do
    test "is the recorded use" do
      last_used_at = NaiveDateTime.utc_now(:second)

      assert LastUsed.last_use(%Credential{last_used_at: last_used_at}) == last_used_at
    end

    test "is :never for a credential created when recording started" do
      credential = %Credential{last_used_at: nil, inserted_at: ~N[2023-10-19 00:00:00]}

      assert LastUsed.last_use(credential) == :never
    end

    test "is :unknown for a credential created before recording started" do
      credential = %Credential{last_used_at: nil, inserted_at: ~N[2023-10-18 23:59:59]}

      assert LastUsed.last_use(credential) == :unknown
    end

    test "is :never for an always-recorded credential" do
      credential = %AlwaysRecordedCredential{
        last_used_at: nil,
        inserted_at: ~N[2000-01-01 00:00:00]
      }

      assert LastUsed.last_use(credential) == :never
    end
  end

  describe "precision/1" do
    test "is the precision of the field" do
      assert LastUsed.precision(%Credential{}) == :timer.minutes(5)
    end
  end

  describe "field options" do
    for precision <- [nil, 0, -1000, 5.0] do
      test "reject a precision of #{inspect(precision)}" do
        assert_raise ArgumentError, ~r/precision must be/, fn ->
          Ecto.ParameterizedType.init(LastUsed, precision: unquote(precision))
        end
      end
    end

    test "require a precision" do
      assert_raise KeyError, fn -> Ecto.ParameterizedType.init(LastUsed, []) end
    end

    for recorded_since <- [~D[2023-10-19], "2023-10-19 00:00:00"] do
      test "reject a recording start of #{inspect(recorded_since)}" do
        assert_raise ArgumentError, ~r/recorded_since must be/, fn ->
          Ecto.ParameterizedType.init(LastUsed,
            precision: :timer.minutes(5),
            recorded_since: unquote(Macro.escape(recorded_since))
          )
        end
      end
    end
  end
end
