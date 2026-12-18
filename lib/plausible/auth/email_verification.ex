defmodule Plausible.Auth.EmailVerification do
  @moduledoc """
  API for verifying emails.
  """

  use Plausible

  import Ecto.Query, only: [from: 2]

  alias Plausible.Auth
  alias Plausible.Auth.EmailActivationCode
  alias Plausible.Repo

  require Logger

  @expiration_hours 4

  @spec enabled?() :: boolean()
  def enabled?() do
    ee?() or
      Keyword.fetch!(Application.get_env(:plausible, :selfhost), :enable_email_verification)
  end

  @spec any?(Auth.User.t()) :: boolean()
  def any?(user) do
    Repo.exists?(from(v in EmailActivationCode, where: v.user_id == ^user.id))
  end

  @spec issue_code(Auth.User.t(), for: :signup | :email_change, now: NaiveDateTime.t()) ::
          {:ok, EmailActivationCode.t()}
          | {:error, :already_verified | :unknown_error | :suppressed}
  def issue_code(user, opts) do
    now = Keyword.get(opts, :now, NaiveDateTime.utc_now())
    issue_code(user, Keyword.fetch!(opts, :for), now)
  end

  defp issue_code(%{email_verified: true}, :signup, _now), do: {:error, :already_verified}
  defp issue_code(user, :signup, now), do: send_code(user, user.email, now)
  defp issue_code(user, :email_change, now), do: send_code(user, user.pending_email, now)

  defp send_code(user, recipient, now) do
    now = NaiveDateTime.truncate(now, :second)

    verification =
      user
      |> EmailActivationCode.new(now)
      |> Repo.insert!(
        on_conflict: [
          set: [
            issued_at: now,
            code: EmailActivationCode.generate_code()
          ]
        ],
        conflict_target: :user_id,
        returning: true
      )

    email_template =
      PlausibleWeb.Email.activation_email(user, recipient, verification.code)

    case Plausible.Mailer.send(email_template) do
      :ok ->
        Logger.debug(
          "E-mail verification e-mail sent. In dev environment GET /sent-emails for details."
        )

        {:ok, verification}

      error ->
        error
    end
  end

  @spec verify_code(Auth.User.t(), String.t() | non_neg_integer()) ::
          :ok | {:error, :already_verified | :incorrect | :expired}
  def verify_code(%{email_verified: true}, _code), do: {:error, :already_verified}

  def verify_code(user, code) do
    with {:ok, verification} <- get_verification(user, code) do
      Repo.transaction(fn ->
        user
        |> Ecto.Changeset.change(email_verified: true)
        |> Repo.update!()

        Repo.delete_all(from(c in EmailActivationCode, where: c.id == ^verification.id))
      end)

      :ok
    end
  end

  @spec consume_code(Auth.User.t(), String.t()) :: :ok | {:error, :incorrect | :expired}
  def consume_code(user, code) do
    with {:ok, verification} <- get_verification(user, code) do
      use_once(verification)
    end
  end

  defp get_verification(user, code) do
    verification = Repo.get_by(EmailActivationCode, user_id: user.id, code: code)

    cond do
      is_nil(verification) ->
        {:error, :incorrect}

      expired?(verification) ->
        {:error, :expired}

      true ->
        {:ok, verification}
    end
  end

  @spec expired?(EmailActivationCode.t()) :: boolean()
  def expired?(verification) do
    expiration_time = NaiveDateTime.shift(NaiveDateTime.utc_now(), hour: -1 * @expiration_hours)
    NaiveDateTime.before?(verification.issued_at, expiration_time)
  end

  defp use_once(verification) do
    case Repo.delete_all(from(c in EmailActivationCode, where: c.id == ^verification.id)) do
      {1, _} -> :ok
      {0, _} -> {:error, :incorrect}
    end
  end

  @spec revoke_code(Auth.User.t()) :: :ok
  def revoke_code(user) do
    Repo.delete_all(from(c in EmailActivationCode, where: c.user_id == ^user.id))
    :ok
  end
end
