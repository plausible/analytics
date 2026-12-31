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

    activation_code =
      user
      |> EmailActivationCode.new(recipient, now)
      |> Repo.insert!(
        on_conflict: [
          set: [
            issued_at: now,
            sent_to: recipient,
            code: EmailActivationCode.generate_code()
          ]
        ],
        conflict_target: :user_id,
        returning: true
      )

    email_template =
      PlausibleWeb.Email.activation_email(user, recipient, activation_code.code)

    case Plausible.Mailer.send(email_template) do
      :ok ->
        Logger.debug(
          "E-mail verification e-mail sent. In dev environment GET /sent-emails for details."
        )

        {:ok, activation_code}

      error ->
        error
    end
  end

  @spec verify_code(Auth.User.t(), String.t()) ::
          :ok | {:error, :already_verified | :incorrect | :expired}
  def verify_code(%{email_verified: true}, _code), do: {:error, :already_verified}

  def verify_code(user, code) do
    result =
      Ecto.Multi.new()
      |> consume_code(user, user.email, code)
      |> Ecto.Multi.update(:user, Auth.User.verify_email_changeset(user))
      |> Repo.transaction()

    case result do
      {:ok, _} -> :ok
      {:error, _step, reason, _context} -> {:error, reason}
    end
  end

  @spec consume_code(Ecto.Multi.t(), Auth.User.t(), String.t(), String.t()) :: Ecto.Multi.t()
  def consume_code(multi, user, sent_to, code) do
    Ecto.Multi.run(multi, :activation_code, fn _repo, _changes ->
      with {:ok, activation_code} <- get_activation_code(user, sent_to, code),
           :ok <- use_once(activation_code) do
        {:ok, activation_code}
      end
    end)
  end

  defp get_activation_code(user, sent_to, code) do
    activation_code =
      Repo.get_by(EmailActivationCode, user_id: user.id, sent_to: sent_to, code: code)

    cond do
      is_nil(activation_code) ->
        {:error, :incorrect}

      expired?(activation_code) ->
        {:error, :expired}

      true ->
        {:ok, activation_code}
    end
  end

  defp expired?(activation_code) do
    expiration_time = NaiveDateTime.shift(NaiveDateTime.utc_now(), hour: -1 * @expiration_hours)
    NaiveDateTime.before?(activation_code.issued_at, expiration_time)
  end

  defp use_once(activation_code) do
    case Repo.delete_all(from(c in EmailActivationCode, where: c.id == ^activation_code.id)) do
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
