defmodule PlausibleWeb.SettingsControllerSyncTest do
  use PlausibleWeb.ConnCase
  use Bamboo.Test
  use Plausible.Repo

  alias Plausible.Auth.User

  describe "PUT /settings/email" do
    setup [:create_user, :log_in]

    @tag :ce_build_only
    test "updates email but DOES NOT force reverification when feature disabled", %{
      conn: conn,
      user: user
    } do
      patch_env(:selfhost, enable_email_verification: false)

      password = "very-long-very-secret-123"

      user
      |> User.set_password(password)
      |> Repo.update!()

      assert user.email_verified

      conn =
        post(conn, ~p"/settings/security/email", %{
          "user" => %{"email" => "new" <> user.email, "password" => password}
        })

      assert redirected_to(conn, 302) ==
               ~p"/settings/security#update-email"

      assert Phoenix.Flash.get(conn.assigns.flash, :success) =~ "new#{user.email}"

      updated_user = Repo.reload!(user)

      assert updated_user.email == "new" <> user.email
      assert updated_user.previous_email == user.email
      assert updated_user.email_verified

      assert_no_emails_delivered()
    end

    @tag :ee_only
    @tag :capture_log
    test "keeps the pending email and shows an error when the code cannot be sent", %{
      conn: conn,
      user: user
    } do
      bypass = Bypass.open()

      original_base_uri = Application.get_env(:bamboo, :postmark_base_uri)
      Application.put_env(:bamboo, :postmark_base_uri, "http://localhost:#{bypass.port}")
      on_exit(fn -> Application.put_env(:bamboo, :postmark_base_uri, original_base_uri) end)

      patch_env(Plausible.Mailer, adapter: Bamboo.PostmarkAdapter, api_key: "test-key")

      Bypass.expect_once(bypass, "POST", "/email", fn conn ->
        Plug.Conn.resp(conn, 422, Jason.encode!(%{"ErrorCode" => 300, "Message" => "Invalid"}))
      end)

      password = "very-long-very-secret-123"

      user
      |> User.set_password(password)
      |> Repo.update!()

      conn =
        post(conn, ~p"/settings/security/email", %{
          "user" => %{"email" => "new" <> user.email, "password" => password}
        })

      assert redirected_to(conn, 302) == ~p"/settings/security"

      assert Phoenix.Flash.get(conn.assigns.flash, :error) =~
               "We couldn't send a code to new#{user.email}"

      page = conn |> get(~p"/settings/security") |> html_response(200) |> text()
      assert page =~ "Enter the code we sent to new#{user.email}."
    end
  end
end
