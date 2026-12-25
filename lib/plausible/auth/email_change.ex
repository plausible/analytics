defmodule Plausible.Auth.EmailChange do
  @moduledoc """
  API for changing user emails.

  A change has two steps. `request/3` sends a code to the new email.
  `confirm/2` checks the code and makes the new email the login address.
  `cancel/1` stops a pending change.
  """

  alias Plausible.Auth
  alias Plausible.Auth.EmailVerification
  alias Plausible.Repo

  @doc """
  Requests a change of the user's email to `email`.

  Checks `password`, saves `email` as the pending email, sends a code to it
  and returns `{:ok, :pending, user}`. When email verification is off,
  changes the email directly and returns `{:ok, :changed, user}`.
  """
  @spec request(Auth.User.t(), String.t() | nil, String.t() | nil) ::
          {:ok, :pending | :changed, Auth.User.t()}
          | {:error, Ecto.Changeset.t() | :not_verified | :unknown_error | :suppressed}
  def request(%{email_verified: false}, _email, _password), do: {:error, :not_verified}

  def request(user, email, password) do
    params = %{email: email, password: password}

    if EmailVerification.enabled?() do
      ask_for_confirmation(user, params)
    else
      change_now(user, params)
    end
  end

  defp ask_for_confirmation(user, params) do
    with {:ok, user} <- Repo.update(Auth.User.request_email_change_changeset(user, params)),
         {:ok, _} <- EmailVerification.issue_code(user, for: :email_change) do
      {:ok, :pending, user}
    end
  end

  defp change_now(user, params) do
    with {:ok, user} <- Repo.update(Auth.User.email_changeset(user, params)) do
      {:ok, :changed, user}
    end
  end

  @doc """
  Completes the pending email change.

  `code` is the code that `request/3` sent to the pending email. Makes the
  pending email the current email, invalidates the code and sends a notice
  to the old email.

  Returns the updated user. Returns `{:error, :incorrect}` or
  `{:error, :expired}` for an invalid code, and `{:error, changeset}` if
  another user has the email.
  """
  @spec confirm(Auth.User.t(), String.t()) ::
          {:ok, Auth.User.t()} | {:error, :incorrect | :expired | Ecto.Changeset.t()}
  def confirm(%{email_verified: false}, _code), do: {:error, :incorrect}
  def confirm(%{pending_email: nil}, _code), do: {:error, :incorrect}

  def confirm(user, code) do
    result =
      Ecto.Multi.new()
      |> EmailVerification.consume_code(user, code)
      |> Ecto.Multi.update(:user, Auth.User.confirm_email_change_changeset(user))
      |> Repo.transaction()

    case result do
      {:ok, %{user: updated_user}} ->
        updated_user
        |> PlausibleWeb.Email.email_changed_email(user.email)
        |> Plausible.Mailer.send()

        {:ok, updated_user}

      {:error, _step, reason, _context} ->
        {:error, reason}
    end
  end

  @doc """
  Sends a new code to the pending email. The new code replaces the old one.

  Returns `{:error, :not_pending}` if the user has no pending email change.
  """
  @spec resend_code(Auth.User.t()) :: :ok | {:error, :not_pending | :unknown_error | :suppressed}
  def resend_code(%{pending_email: nil}), do: {:error, :not_pending}

  def resend_code(user) do
    with {:ok, _} <- EmailVerification.issue_code(user, for: :email_change) do
      :ok
    end
  end

  @doc """
  Cancels the pending email change.

  Removes the pending email and invalidates its code.
  """
  @spec cancel(Auth.User.t()) :: :ok
  def cancel(user) do
    {:ok, _} =
      Repo.transact(fn ->
        EmailVerification.revoke_code(user)
        Repo.update(Auth.User.cancel_email_change_changeset(user))
      end)

    :ok
  end
end
