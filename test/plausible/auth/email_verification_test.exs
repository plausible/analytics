defmodule Plausible.Auth.EmailVerificationTest do
  use Plausible.DataCase, async: true
  use Bamboo.Test

  alias Plausible.Auth

  describe "issue_code/2" do
    test "a signup code is sent to the user's email" do
      user = insert(:user, email_verified: false)

      assert {:ok, code} = Auth.EmailVerification.issue_code(user, for: :signup)
      assert code.sent_to == user.email
    end

    test "an email change code is sent to the pending email" do
      user = insert(:user, pending_email: "new@example.com")

      assert {:ok, code} = Auth.EmailVerification.issue_code(user, for: :email_change)
      assert code.sent_to == "new@example.com"
    end

    test "a reissued code replaces the address it was sent to" do
      user = insert(:user, pending_email: "first@example.com")
      {:ok, _} = Auth.EmailVerification.issue_code(user, for: :email_change)

      user = user |> Ecto.Changeset.change(pending_email: "second@example.com") |> Repo.update!()
      {:ok, _} = Auth.EmailVerification.issue_code(user, for: :email_change)

      assert Repo.get_by!(Auth.EmailActivationCode, user_id: user.id).sent_to ==
               "second@example.com"
    end
  end

  describe "verify_code/2" do
    test "an email change code cannot verify the user's email" do
      user = insert(:user, email_verified: false, pending_email: "new@example.com")
      {:ok, %{code: code}} = Auth.EmailVerification.issue_code(user, for: :email_change)

      assert {:error, :incorrect} = Auth.EmailVerification.verify_code(user, code)
      refute Repo.reload!(user).email_verified
    end

    test "a code sent to an old email cannot verify the user's email" do
      user = insert(:user, email_verified: false)
      {:ok, %{code: code}} = Auth.EmailVerification.issue_code(user, for: :signup)

      user = user |> Ecto.Changeset.change(email: "other@example.com") |> Repo.update!()

      assert {:error, :incorrect} = Auth.EmailVerification.verify_code(user, code)
      refute Repo.reload!(user).email_verified
    end
  end
end
