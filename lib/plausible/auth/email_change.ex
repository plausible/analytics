defmodule Plausible.Auth.EmailChange do
  @moduledoc """
  API for changing user emails.

  `confirm/2` checks the code that was sent to the pending email and makes
  the pending email the login address. `cancel/1` stops a pending change.
  """

  alias Plausible.Auth
  alias Plausible.Auth.EmailVerification
  alias Plausible.Repo

  @doc """
  Completes the pending email change.

  `code` is the code that was sent to the pending email. Makes the
  pending email the current email and invalidates the code.

  Returns the updated user. Returns `{:error, :incorrect}` or
  `{:error, :expired}` for an invalid code, and `{:error, changeset}` if
  another user has the email.
  """
  @spec confirm(Auth.User.t(), String.t()) ::
          {:ok, Auth.User.t()} | {:error, :incorrect | :expired | Ecto.Changeset.t()}
  def confirm(%{pending_email: nil}, _code), do: {:error, :incorrect}

  def confirm(user, code) do
    Repo.transact(fn ->
      with :ok <- EmailVerification.consume_code(user, code) do
        Repo.update(Auth.User.confirm_email_change_changeset(user))
      end
    end)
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
