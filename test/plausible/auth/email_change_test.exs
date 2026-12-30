defmodule Plausible.Auth.EmailChangeTest do
  use Plausible.DataCase, async: true
  use Bamboo.Test

  alias Plausible.Auth

  describe "request/3" do
    test "an unverified user cannot request a change" do
      password = "very-long-very-secret-123"

      user =
        insert(:user, email_verified: false)
        |> Auth.User.set_password(password)
        |> Repo.update!()

      assert {:error, :not_verified} =
               Auth.EmailChange.request(user, "new" <> user.email, password)

      assert Repo.reload!(user).pending_email == nil
      assert_no_emails_delivered()
    end
  end

  describe "confirm/2" do
    setup do
      user = insert(:user)
      user = user |> Ecto.Changeset.change(pending_email: "new" <> user.email) |> Repo.update!()

      {:ok, user: user}
    end

    test "a signup code cannot confirm the change", %{user: user} do
      user = user |> Ecto.Changeset.change(email_verified: false) |> Repo.update!()
      {:ok, %{code: code}} = Auth.EmailVerification.issue_code(user, for: :signup)

      assert {:error, :incorrect} = Auth.EmailChange.confirm(user, code)
      assert Repo.reload!(user).email == user.email
    end

    test "a code sent to an old pending email cannot confirm the change", %{user: user} do
      {:ok, %{code: code}} = Auth.EmailVerification.issue_code(user, for: :email_change)

      user = user |> Ecto.Changeset.change(pending_email: "other@example.com") |> Repo.update!()

      assert {:error, :incorrect} = Auth.EmailChange.confirm(user, code)
      assert Repo.reload!(user).email == user.email
    end

    test "a confirm with an outdated user after a cancel changes nothing", %{user: user} do
      user_in_flight = Repo.reload!(user)
      {:ok, %{code: code}} = Auth.EmailVerification.issue_code(user, for: :email_change)

      Auth.EmailChange.cancel(user_in_flight)

      assert {:error, :incorrect} = Auth.EmailChange.confirm(user_in_flight, code)
      assert Repo.reload!(user).email == user.email
    end
  end
end
