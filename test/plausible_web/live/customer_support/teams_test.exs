defmodule PlausibleWeb.Live.CustomerSupport.TeamsTest do
  # Some of the tests enable billing_subscription feature flag
  use PlausibleWeb.ConnCase, async: true
  @moduletag :ee_only

  on_ee do
    import Phoenix.LiveViewTest

    alias Plausible.Auth.SSO

    require Plausible.Billing.Subscription.Status

    defp open_team(id, qs \\ []) do
      ~p"/cs/teams/team/#{id}?#{qs}"
    end

    defp submit_hourly_api_request_limit(conn, team, plan, limit) do
      {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))

      lv
      |> element(~s|button[phx-click="edit-plan"][phx-value-id="#{plan.id}"]|)
      |> render_click()

      lv
      |> element("form#save-plan")
      |> render_submit(%{"enterprise_plan" => %{"hourly_api_request_limit" => limit}})

      assert text(render(lv)) =~ "Plan updated"
    end

    defp team_page_text(conn, team) do
      {:ok, _lv, html} = live(conn, open_team(team.id))
      text(html)
    end

    setup [:create_user, :log_in, :create_site]

    setup %{user: user} do
      patch_env(:super_admin_user_ids, [user.id])
    end

    describe "overview" do
      test "renders", %{conn: conn, user: user} do
        team = team_of(user)
        new_site(owner: user)
        new_site(owner: user, consolidated: true)
        add_member(team, role: :editor)

        {:ok, _lv, html} = live(conn, open_team(team.id))
        text = text(html)

        assert text =~ team.name
        assert text =~ "Sites (2/10)"
        assert text =~ "Members (1/10)"
      end

      test "renders unlimited limits", %{conn: conn, user: user} do
        owner = new_user(team: [inserted_at: ~N[2021-01-01 00:00:00]])
        subscribe_to_enterprise_plan(owner, team_member_limit: :unlimited)
        team = team_of(owner)
        add_member(team, user: user, role: :editor)
        new_site(owner: owner)

        {:ok, _lv, html} = live(conn, open_team(team.id))
        text = text(html)

        assert text =~ team.name
        assert text =~ "Sites (1/unlimited)"
        assert text =~ "Members (1/unlimited)"
      end

      @tag :skip_extra_billing_run
      test "shows Classic next to the subscription status", %{conn: conn, user: user} do
        team = user |> subscribe_to_growth_plan() |> team_of()

        text = team_page_text(conn, team)

        assert text =~ "Active (Classic)"
        refute text =~ "(Billing)"
      end

      test "shows Billing next to the subscription status", %{conn: conn, user: user} do
        team =
          team_of(user)
          |> Ecto.Changeset.change(billing_customer_id: "ctm_1")
          |> Plausible.Repo.update!()

        insert(:billing_subscription, team: team, billing_customer_id: "ctm_1")

        text = team_page_text(conn, team)

        assert text =~ "Active (Billing)"
        refute text =~ "(Classic)"
      end

      @tag :skip_extra_billing_run
      test "shows Billing for a team whose Classic subscription was imported", %{
        conn: conn,
        user: user
      } do
        team = user |> subscribe_to_growth_plan() |> team_of()

        team =
          team
          |> Ecto.Changeset.change(billing_customer_id: "ctm_1")
          |> Plausible.Repo.update!()

        insert(:billing_subscription, team: team, billing_customer_id: "ctm_1")

        text = team_page_text(conn, team)

        assert text =~ "Active (Billing)"
        refute text =~ "(Classic)"
      end

      @tag :skip_extra_billing_run
      test "links a Classic subscription to Paddle Classic", %{conn: conn, user: user} do
        team = user |> subscribe_to_growth_plan() |> team_of()
        subscription = Plausible.Teams.with_subscription(team).subscription

        {:ok, lv, _html} = live(conn, open_team(team.id))

        url =
          "https://vendors.paddle.com/subscriptions/customers/manage/" <>
            subscription.paddle_subscription_id

        assert has_element?(lv, ~s|a[href="#{url}"]|, "Active")
      end

      test "links a Billing subscription to Paddle Billing", %{conn: conn, user: user} do
        team =
          team_of(user)
          |> Ecto.Changeset.change(billing_customer_id: "ctm_1")
          |> Plausible.Repo.update!()

        insert(:billing_subscription,
          team: team,
          billing_customer_id: "ctm_1",
          billing_subscription_id: "sub_01m8v5apy59hk4a3cagshd1h2f"
        )

        {:ok, lv, _html} = live(conn, open_team(team.id))

        url = "https://sandbox-vendors.paddle.com/subscriptions-v2/sub_01m8v5apy59hk4a3cagshd1h2f"

        assert has_element?(lv, ~s|a[href="#{url}"]|, "Active")
      end

      test "shows no Paddle type for a team without a Paddle subscription", %{
        conn: conn,
        user: user
      } do
        team = team_of(user)
        {:ok, free_team} = Plausible.Teams.get_or_create(new_user())
        insert(:free_subscription, team: free_team)

        for team <- [team, free_team] do
          text = team_page_text(conn, team)

          refute text =~ "(Classic)"
          refute text =~ "(Billing)"
        end
      end

      test "delete team", %{conn: conn, user: user} do
        team = team_of(user)
        {:ok, lv, _html} = live(conn, open_team(team.id))

        lv
        |> element(~s|button[phx-click="delete-team"]|)
        |> render_click()

        assert_redirect(lv, ~p"/cs")

        refute Plausible.Repo.get(Plausible.Teams.Team, team.id)
      end

      test "delete team with active subscription", %{conn: conn, user: user} do
        user = subscribe_to_growth_plan(user)
        team = team_of(user)
        {:ok, lv, _html} = live(conn, open_team(team.id))

        lv
        |> element(~s|button[phx-click="delete-team"]|)
        |> render_click()

        text = lv |> render() |> text()

        assert text =~ "The team has an active subscription which must be canceled first"

        assert Plausible.Repo.get(Plausible.Teams.Team, team.id)
      end

      test "grace period handling", %{conn: conn, user: user} do
        team = team_of(user)
        {:ok, _, html} = live(conn, open_team(team.id))
        refute text(html) =~ "Lock"
        refute text(html) =~ "Unlock"

        Plausible.Teams.start_grace_period(team)

        {:ok, lv, html} = live(conn, open_team(team.id))

        assert element_exists?(html, ~s|a[phx-click="lock"]|)
        assert element_exists?(html, ~s|a[phx-click="unlock"]|)

        refute Plausible.Repo.reload!(team).locked

        lv |> element(~s|a[phx-click="lock"]|) |> render_click()

        team = Plausible.Repo.reload!(team)
        assert team.locked
        assert team.grace_period.is_over

        lv |> element(~s|a[phx-click="unlock"]|) |> render_click()

        team = Plausible.Repo.reload!(team)
        refute team.locked
        refute team.grace_period
      end

      test "refund lock handling", %{conn: conn, user: user} do
        team = team_of(user)
        {:ok, _lv, html} = live(conn, open_team(team.id))
        refute text(html) =~ "Refund Lock"
        refute text(html) =~ "Locked"

        subscribe_to_growth_plan(user,
          status: Plausible.Billing.Subscription.Status.deleted()
        )

        {:ok, lv, html} = live(conn, open_team(team.id))

        assert text(html) =~ "Refund Lock"
        lv |> element(~s|a[phx-click="refund-lock"]|) |> render_click()

        assert text(render(lv)) =~ "Locked"

        team = Plausible.Repo.reload!(team)
        assert team.locked
        refute team.grace_period

        assert Date.diff(
                 Plausible.Teams.with_subscription(team).subscription.next_bill_date,
                 Date.utc_today()
               ) == -1

        # make sure this team doesn't unlock automatically
        Plausible.Workers.LockSites.perform(nil)
        team = Plausible.Repo.reload!(team)
        assert team.locked
      end

      test "trial expiry date update, updates accept traffic until too", %{conn: conn, user: user} do
        team = team_of(user)
        {:ok, lv, _html} = live(conn, open_team(team.id))

        lv
        |> element("form")
        |> render_submit(%{
          "team" => %{"trial_expiry_date" => "2029-01-01"}
        })

        html = render(lv)

        assert text_of_attr(html, "#team_trial_expiry_date", "value") == "2029-01-01"
        assert text_of_attr(html, "#team_accept_traffic_until", "value") == "2029-01-15"
      end

      test "prolonging trial_expiry_date cancels a pending expired-trial deletion schedule", %{
        conn: conn,
        user: user
      } do
        team = team_of(user)

        schedule =
          insert(:team_deletion_schedule,
            team: team,
            category: :expired_trial,
            status: :scheduled,
            deletion_date: ~D[2026-10-19]
          )

        {:ok, lv, html} = live(conn, open_team(team.id))

        assert text(html) =~ "Deletion scheduled"

        future_date = Date.utc_today() |> Date.add(30) |> Date.to_iso8601()

        lv
        |> element(~s|form[phx-submit="save-team"]|)
        |> render_submit(%{"team" => %{"trial_expiry_date" => future_date}})

        html = render(lv)
        refute text(html) =~ "Deletion scheduled"

        assert Plausible.Repo.reload!(schedule).status == :cancelled
      end

      test "prolonging an expired trial unlocks the team straight away", %{conn: conn, user: user} do
        team =
          user
          |> team_of()
          |> Ecto.Changeset.change(trial_expiry_date: Date.shift(Date.utc_today(), day: -10))
          |> Plausible.Repo.update!()

        Plausible.Billing.SiteLocker.update_for(team, send_email?: false)
        assert Plausible.Repo.reload!(team).locked

        {:ok, lv, _html} = live(conn, open_team(team.id))

        future_date = Date.utc_today() |> Date.add(30) |> Date.to_iso8601()

        lv
        |> element(~s|form[phx-submit="save-team"]|)
        |> render_submit(%{"team" => %{"trial_expiry_date" => future_date}})

        refute Plausible.Repo.reload!(team).locked
      end

      test "404", %{conn: conn} do
        assert_raise Ecto.NoResultsError, fn ->
          {:ok, _lv, _html} = live(conn, open_team(9999))
        end
      end

      test "does not show a deletion schedule section when there is none", %{
        conn: conn,
        user: user
      } do
        team = team_of(user)

        {:ok, _lv, html} = live(conn, open_team(team.id))

        refute text(html) =~ "Deletion scheduled"
      end

      test "shows an active deletion schedule and allows snoozing it", %{
        conn: conn,
        user: user
      } do
        team = team_of(user)

        schedule =
          insert(:team_deletion_schedule,
            team: team,
            status: :reminder_sent,
            deletion_date: ~D[2026-10-19]
          )

        {:ok, lv, html} = live(conn, open_team(team.id))

        assert text(html) =~ "Deletion scheduled"
        assert element_exists?(html, ~s|form[phx-submit="snooze-schedule"]|)

        future = Date.utc_today() |> Date.add(7)

        lv
        |> element(~s|form[phx-submit="snooze-schedule"]|)
        |> render_submit(%{
          "team_deletion_schedule" => %{
            "snoozed_until" => "#{future}",
            "snooze_note" => "give them time"
          }
        })

        html = render(lv)
        assert text(html) =~ "Snoozed until #{future}"
        assert text(html) =~ "give them time"

        updated = Plausible.Repo.reload!(schedule)
        assert updated.status == :snoozed
        assert updated.snoozed_until == future
        assert updated.snooze_note == "give them time"
      end

      test "rejects a snooze date that isn't in the future", %{conn: conn, user: user} do
        team = team_of(user)

        schedule =
          insert(:team_deletion_schedule,
            team: team,
            status: :reminder_sent,
            deletion_date: ~D[2026-10-19]
          )

        {:ok, lv, _html} = live(conn, open_team(team.id))

        today_iso = Date.to_iso8601(Date.utc_today())

        html =
          lv
          |> element(~s|form[phx-submit="snooze-schedule"]|)
          |> render_submit(%{"team_deletion_schedule" => %{"snoozed_until" => today_iso}})

        assert text(html) =~ "must be in the future"
        assert element_exists?(html, ~s|form[phx-submit="snooze-schedule"]|)

        assert Plausible.Repo.reload!(schedule).status == :reminder_sent
      end

      test "rejects a blank snooze date", %{conn: conn, user: user} do
        team = team_of(user)

        schedule =
          insert(:team_deletion_schedule,
            team: team,
            status: :reminder_sent,
            deletion_date: ~D[2026-10-19]
          )

        {:ok, lv, _html} = live(conn, open_team(team.id))

        html =
          lv
          |> element(~s|form[phx-submit="snooze-schedule"]|)
          |> render_submit(%{"team_deletion_schedule" => %{"snoozed_until" => ""}})

        assert text(html) =~ "can't be blank"
        assert Plausible.Repo.reload!(schedule).status == :reminder_sent
      end

      test "allows unsnoozing a snoozed schedule", %{conn: conn, user: user} do
        team = team_of(user)

        schedule =
          insert(:team_deletion_schedule,
            team: team,
            status: :snoozed,
            snoozed_until: ~D[2026-09-20],
            snooze_note: "customer asked for time",
            deletion_date: ~D[2026-10-19]
          )

        {:ok, lv, html} = live(conn, open_team(team.id))

        assert text(html) =~ "Snoozed until"
        assert element_exists?(html, ~s|button[phx-click="unsnooze-schedule"]|)

        lv |> element(~s|button[phx-click="unsnooze-schedule"]|) |> render_click()

        html = render(lv)
        assert element_exists?(html, ~s|form[phx-submit="snooze-schedule"]|)

        updated = Plausible.Repo.reload!(schedule)
        assert updated.status == :scheduled
        assert updated.is_backlog
      end
    end

    describe "members" do
      test "lists members linking to their user page, and pending invitations without a link",
           %{conn: conn, user: user} do
        team = team_of(user)
        member = add_member(team, user: new_user(email: "member@example.com"), role: :editor)
        invite_member(team, "invitee@example.com", role: :viewer, inviter: user)

        {:ok, _lv, html} = live(conn, open_team(team.id, tab: "members"))

        assert text_of_element(html, ~s|a[href="#{~p"/cs/users/user/#{member.id}"}"]|) =~
                 "member@example.com"

        rows = html |> find("tbody tr") |> Enum.map(&text/1)

        assert Enum.any?(rows, &(&1 =~ "member@example.com" and &1 =~ "membership"))
        assert Enum.any?(rows, &(&1 =~ "invitee@example.com" and &1 =~ "invitation"))

        refute html |> find("tbody a") |> text() =~ "invitee@example.com"
      end

      test "shows no suppression warning for a member whose e-mail isn't suppressed", %{
        conn: conn,
        user: user
      } do
        team = team_of(user)
        member = add_member(team, user: new_user(email: "fine@example.com"), role: :editor)

        {:ok, _lv, html} = live(conn, open_team(team.id, tab: "members"))

        refute element_exists?(
                 html,
                 ~s|a[href="#{~p"/cs/email-suppressions?#{[search: member.email]}"}"]|
               )
      end

      test "shows a suppression warning linking to the suppression search for a suppressed member",
           %{conn: conn, user: user} do
        team = team_of(user)
        member = add_member(team, user: new_user(email: "bounced@example.com"), role: :editor)

        {:ok, _} =
          Plausible.EmailSuppressions.create_from_bounce(%{
            email: member.email,
            reason: :hard_bounce,
            source: :webhook
          })

        {:ok, _lv, html} = live(conn, open_team(team.id, tab: "members"))

        assert element_exists?(
                 html,
                 ~s|a[href="#{~p"/cs/email-suppressions?#{[search: member.email]}"}"]|
               )
      end
    end

    describe "sites" do
      @arrow_down "↓"
      @arrow_up "↑"
      @arrow_up_down "↕"

      test "lists sites belonging to a team", %{conn: conn, user: user} do
        team = team_of(user)
        new_site(owner: user, domain: "primary.example.com/test")
        new_site(owner: user, domain: "consolidated.example.com", consolidated: true)
        new_site(owner: user, domain: "secondary.example.com")
        # other
        new_site(domain: "other.example.com")

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "sites"))
        html = render(lv)
        text = text(html)

        assert element_exists?(html, ~s|a[href="/primary.example.com%2Ftest"]|)
        assert element_exists?(html, ~s|a[href="/primary.example.com%2Ftest/settings/general"]|)

        assert text =~ "primary.example.com/test"
        assert text =~ "secondary.example.com"
        refute text =~ "condolidated.example.com"
        refute text =~ "other.example.com"
      end

      test "paginates sites", %{conn: conn, user: user} do
        team = team_of(user)

        for i <- 1..24 do
          new_site(owner: user, domain: "site-#{String.pad_leading("#{i}", 2, "0")}.example.com")
        end

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "sites"))
        html = render(lv)

        assert element_exists?(html, ~s|nav[aria-label="Pagination"]|)
        assert text(html) =~ "Total of 25 sites"
        assert text(html) =~ "Page 1 of 2"

        lv |> render_patch(open_team(team.id, tab: "sites", page: 2))
        html = render(lv)

        assert text(html) =~ "Page 2 of 2"

        lv |> render_patch(open_team(team.id, tab: "sites", page: 1))
        html = render(lv)

        assert text(html) =~ "Page 1 of 2"
      end

      test "persists sort order across paginated entries", %{conn: conn, user: user} do
        team = team_of(user)

        for i <- 1..24 do
          new_site(owner: user, domain: "site-#{String.pad_leading("#{i}", 2, "0")}.example.com")
        end

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "sites"))

        # sort alphabetically ascending
        lv |> element(~s|th[phx-value-by="alnum"]|) |> render_click()

        html = render(lv)
        page1_domains = extract_domains(html)
        assert page1_domains == Enum.sort(page1_domains)

        lv |> render_patch(open_team(team.id, tab: "sites", page: 2))
        html = render(lv)
        page2_domains = extract_domains(html)

        # should still be alphabetically ascending on page 2
        assert page2_domains == Enum.sort(page2_domains)
        assert Enum.max(page1_domains) < Enum.min(page2_domains)
      end

      test "shows no pagination when sites fit on one page", %{conn: conn, user: user} do
        team = team_of(user)
        new_site(owner: user, domain: "only-site.example.com")

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "sites"))
        html = render(lv)

        refute element_exists?(html, ~s|nav[aria-label="Pagination"]|)
        assert text(html) =~ "only-site.example.com"
      end

      test "sorts by domain ascending when Domain header is clicked", %{conn: conn, user: user} do
        team = team_of(user)
        new_site(owner: user, domain: "zebra.example.com")
        new_site(owner: user, domain: "apple.example.com")
        new_site(owner: user, domain: "mango.example.com")

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "sites"))

        lv
        |> element(~s|th[phx-value-by="alnum"]|)
        |> render_click()

        html = render(lv)
        domains = extract_domains(html)

        assert domains == Enum.sort(domains)
      end

      test "flips to descending when Domain header is clicked twice", %{conn: conn, user: user} do
        team = team_of(user)
        new_site(owner: user, domain: "zebra.example.com")
        new_site(owner: user, domain: "apple.example.com")
        new_site(owner: user, domain: "mango.example.com")

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "sites"))

        lv |> element(~s|th[phx-value-by="alnum"]|) |> render_click()
        lv |> element(~s|th[phx-value-by="alnum"]|) |> render_click()

        html = render(lv)
        domains = extract_domains(html)

        assert domains == Enum.sort(domains, :desc)
      end

      test "flips direction when Traffic header is clicked twice", %{conn: conn, user: user} do
        team = team_of(user)
        new_site(owner: user, domain: "zebra.example.com")
        new_site(owner: user, domain: "apple.example.com")

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "sites"))

        # default is traffic desc, click to flip
        html_after_first = lv |> element(~s|th[phx-value-by="traffic"]|) |> render_click()
        html_after_second = lv |> element(~s|th[phx-value-by="traffic"]|) |> render_click()

        assert text(html_after_first) =~ @arrow_up
        assert text(html_after_second) =~ @arrow_down
      end

      test "switches from traffic sort to domain sort", %{conn: conn, user: user} do
        team = team_of(user)
        new_site(owner: user, domain: "zebra.example.com")
        new_site(owner: user, domain: "apple.example.com")

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "sites"))

        # default active column is traffic down
        assert text(render(lv)) =~ @arrow_down

        lv |> element(~s|th[phx-value-by="alnum"]|) |> render_click()

        html = render(lv)
        domains = extract_domains(html)

        # now sorted alphabetically
        assert domains == Enum.sort(domains)
      end

      test "shows sort arrow only on active column", %{conn: conn, user: user} do
        team = team_of(user)
        new_site(owner: user, domain: "apple.example.com")

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "sites"))

        html = render(lv)
        traffic_th = text_of_element(html, ~s|th[phx-value-by="traffic"]|)
        domain_th = text_of_element(html, ~s|th[phx-value-by="alnum"]|)

        # traffic is the default active sort, has a directional arrow
        assert traffic_th =~ @arrow_down
        refute traffic_th =~ @arrow_up_down

        # domain sort is inactive
        assert domain_th =~ @arrow_up_down
        refute domain_th =~ @arrow_up
        refute domain_th =~ @arrow_down
      end
    end

    @create_consolidated_view_button ~s|button[phx-click="create-consolidated-view"]|
    @delete_consolidated_view_button ~s|button[phx-click="delete-consolidated-view"]|
    @consolidated_views_tab_content ~s|div[data-test-id="consolidated-views-tab-content"]|

    describe "consolidated views" do
      test "renders button to create one if none exist yet", %{conn: conn, user: user} do
        team = team_of(user)

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "consolidated_views"))
        html = render(lv)

        assert text_of_element(html, @consolidated_views_tab_content) =~
                 "This team does not have a consolidated view yet"

        assert text_of_element(html, @create_consolidated_view_button) == "Create one"
      end

      test "can create a consolidated view for team", %{conn: conn, user: user} do
        new_site(owner: user)
        new_site(owner: user)
        team = user |> team_of() |> Plausible.Teams.complete_setup()

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "consolidated_views"))

        lv |> element(@create_consolidated_view_button) |> render_click()

        assert Plausible.ConsolidatedView.get(team)
      end

      test "renders existing consolidated view", %{conn: conn, user: user} do
        new_site(owner: user)
        team = team_of(user)
        new_consolidated_view(team)

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "consolidated_views"))
        html = render(lv)

        table_text = text_of_element(html, @consolidated_views_tab_content)

        assert table_text =~ team.identifier
        assert table_text =~ "Dashboard"

        assert element_exists?(html, @delete_consolidated_view_button)
      end

      test "can delete consolidated view", %{conn: conn, user: user} do
        new_site(owner: user)
        team = team_of(user)
        new_consolidated_view(team)

        assert Plausible.ConsolidatedView.get(team)

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "consolidated_views"))

        lv |> element(@delete_consolidated_view_button) |> render_click()

        refute Plausible.ConsolidatedView.get(team)
      end
    end

    describe "billing" do
      test "renders custom plan form", %{conn: conn, user: user} do
        lv = open_custom_plan(conn, team_of(user))
        html = render(lv)

        assert element_exists?(
                 html,
                 ~s|form#save-plan[phx-submit="save-plan"][phx-change="estimate-cost"]|
               )
      end

      test "renders custom plan form without plan IDs for Billing", %{conn: conn, user: user} do
        team = team_of(user)
        FunWithFlags.enable(:billing_subscriptions, for_actor: team)
        lv = open_custom_plan(conn, team)
        html = render(lv)

        refute element_exists?(html, ~s|input[name="enterprise_plan[paddle_plan_id]"]|)
        refute element_exists?(html, ~s|input[name="enterprise_plan[billing_product_id]"]|)
        refute element_exists?(html, ~s|input[name="enterprise_plan[billing_price_id]"]|)
        assert element_exists?(html, ~s|input[name="price[amount]"]|)

        # As a default, EUR is suggested for price but not enforced

        assert element_exists?(
                 html,
                 ~s|select[name="price[currency]"]:has(option[value="EUR"][selected])|
               )

        refute element_exists?(html, ~s|select[name="price[currency]"][value="EUR"][readonly]|)
      end

      @tag :skip_extra_billing_run
      test "blocks plan changes until the Classic subscription is in Paddle Billing", %{
        conn: conn,
        user: user
      } do
        user |> subscribe_to_enterprise_plan()
        team = team_of(user)
        FunWithFlags.enable(:billing_subscriptions, for_actor: team)

        {:ok, _lv, html} = live(conn, open_team(team.id, tab: :billing))

        assert text(html) =~ "Subscription not in Paddle Billing yet"
        refute element_exists?(html, "button#new-custom-plan")
        refute element_exists?(html, ~s|button[phx-click="edit-plan"]|)
      end

      test "explains what happens to a new plan after saving", %{conn: conn, user: user} do
        team = team_of(user)

        html = conn |> open_custom_plan(team) |> render() |> text()
        assert html =~ "Paddle Classic plan"
        assert html =~ "Nothing is sent to Paddle"

        FunWithFlags.enable(:billing_subscriptions, for_actor: team)

        html = conn |> open_custom_plan(team) |> render() |> text()
        assert html =~ "Paddle Billing plan"
        assert html =~ "Saving creates a product and a price in Paddle Billing"
      end

      test "estimates the price", %{conn: conn, user: user} do
        lv = open_custom_plan(conn, team_of(user))

        lv
        |> element(~s|form#save-plan|)
        |> render_change(%{
          "enterprise_plan" => %{
            "billing_interval" => "yearly",
            "monthly_pageview_limit" => "20000000",
            "site_limit" => "1000",
            "team_member_limit" => "30",
            "hourly_api_request_limit" => "1000",
            "features[]" => %{
              "stats_api" => "false",
              "outbound_links" => "false",
              "form_submissions" => "false",
              "file_downloads" => "false",
              "funnels" => "false",
              "props" => "false",
              "shared_segments" => "false",
              "revenue_goals" => "false",
              "site_segments" => "false",
              "site_annotations" => "false",
              "shared_links" => "true",
              "sites_api" => "true"
            }
          }
        })

        html = render(lv)
        assert text_of_attr(html, ~s|#cost-estimate|, "value") == "12380.00"
      end

      test "saves custom plan", %{conn: conn, user: user} do
        lv = open_custom_plan(conn, team_of(user))

        lv
        |> element(~s|form#save-plan|)
        |> render_change(%{
          "enterprise_plan" => %{
            "paddle_plan_id" => "1111",
            "billing_interval" => "yearly",
            "monthly_pageview_limit" => "20000000",
            "site_limit" => "1000",
            "team_member_limit" => "30",
            "hourly_api_request_limit" => "1000",
            "features[]" => %{
              "stats_api" => "false",
              "outbound_links" => "false",
              "form_submissions" => "false",
              "file_downloads" => "false",
              "funnels" => "false",
              "props" => "false",
              "shared_segments" => "false",
              "revenue_goals" => "false",
              "site_segments" => "false",
              "site_annotations" => "false",
              "shared_links" => "true",
              "sites_api" => "true",
              "sso" => "false",
              "consolidated_view" => "true"
            }
          }
        })

        lv |> element("form#save-plan") |> render_submit()
        html = render(lv)
        assert text(html) =~ "Plan saved"

        team_id = team_of(user).id

        assert [
                 %Plausible.Billing.EnterprisePlan{
                   billing_interval: :yearly,
                   features: [
                     Plausible.Billing.Feature.ConsolidatedView,
                     Plausible.Billing.Feature.SharedLinks,
                     Plausible.Billing.Feature.SitesAPI
                   ],
                   hourly_api_request_limit: 1000,
                   monthly_pageview_limit: 20_000_000,
                   paddle_plan_id: "1111",
                   site_limit: 1000,
                   team_id: ^team_id,
                   team_member_limit: 30
                 }
               ] = Plausible.Repo.all(Plausible.Billing.EnterprisePlan)
      end

      test "creates the product and the price in Paddle Billing",
           %{conn: conn, user: user} do
        team = team_of(user)
        FunWithFlags.enable(:billing_subscriptions, for_actor: team)
        stub_paddle_billing(self())
        lv = open_custom_plan(conn, team)

        lv
        |> element(~s|form#save-plan|)
        |> render_change(%{
          "enterprise_plan" => billing_plan_params(),
          "price" => %{"amount" => "1088.50", "currency" => "USD"}
        })

        lv |> element("form#save-plan") |> render_submit()
        assert text(render(lv)) =~ "Plan saved"

        assert [
                 %Plausible.Billing.EnterprisePlan{
                   paddle_plan_id: nil,
                   billing_product_id: "pro_new",
                   billing_price_id: "pri_new",
                   site_limit: 1000
                 }
               ] = Plausible.Repo.all(Plausible.Billing.EnterprisePlan)

        assert_received {:post, "https://sandbox-api.paddle.com/prices",
                         %{unit_price: %{amount: "108850", currency_code: :USD}}}
      end

      test "enforces the currency of currently active subscription for Paddle Billing price input",
           %{conn: conn, user: user} do
        team = team_of(user)

        subscribe_to_billing_plan(team, billing_plan(4, :growth, 10_000).billing_monthly_price_id,
          currency_code: "GBP"
        )

        FunWithFlags.enable(:billing_subscriptions, for_actor: team)
        stub_paddle_billing(self())
        lv = open_custom_plan(conn, team)
        html = render(lv)

        assert element_exists?(html, ~s|input[name="price[amount]"]|)

        assert element_exists?(
                 html,
                 ~s|select[name="price[currency]"][readonly]:has(option[value="GBP"][selected])|
               )
      end

      test "does not enforce the currency of canceled subscription for Paddle Billing price input",
           %{conn: conn, user: user} do
        team = team_of(user)

        subscribe_to_billing_plan(team, billing_plan(4, :growth, 10_000).billing_monthly_price_id,
          currency_code: "GBP",
          status: :deleted
        )

        FunWithFlags.enable(:billing_subscriptions, for_actor: team)
        stub_paddle_billing(self())
        lv = open_custom_plan(conn, team)
        html = render(lv)

        assert element_exists?(html, ~s|input[name="price[amount]"]|)

        refute element_exists?(
                 html,
                 ~s|select[name="price[currency]"][readonly]|
               )

        assert element_exists?(
                 html,
                 ~s|select[name="price[currency]"]:has(option[value="EUR"][selected])|
               )
      end

      test "doesn't save the plan when the price is invalid", %{conn: conn, user: user} do
        team = team_of(user)
        FunWithFlags.enable(:billing_subscriptions, for_actor: team)
        lv = open_custom_plan(conn, team)

        lv
        |> element(~s|form#save-plan|)
        |> render_change(%{
          "enterprise_plan" => billing_plan_params(),
          "price" => %{"amount" => "10.555", "currency" => "USD"}
        })

        lv |> element("form#save-plan") |> render_submit()

        assert text(render(lv)) =~ "Price must be a positive amount"
        assert Plausible.Repo.all(Plausible.Billing.EnterprisePlan) == []
      end

      test "replaces the Paddle Billing price when the price of a plan changes", %{
        conn: conn,
        user: user
      } do
        team = team_of(user)
        FunWithFlags.enable(:billing_subscriptions, for_actor: team)
        stub_paddle_billing(self())

        plan =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: nil,
            billing_interval: :yearly,
            billing_product_id: "pro_1",
            billing_price_id: "pri_1"
          )

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))

        html =
          lv
          |> element(~s|button[phx-click="edit-plan"][phx-value-id="#{plan.id}"]|)
          |> render_click()

        assert html =~ "1088.00"

        lv
        |> element("form#save-plan")
        |> render_submit(%{"price" => %{"amount" => "999", "currency" => "EUR"}})

        assert text(render(lv)) =~ "Plan updated"
        assert Plausible.Repo.reload!(plan).billing_price_id == "pri_new"

        assert_received {:post, "https://sandbox-api.paddle.com/prices",
                         %{product_id: "pro_1", unit_price: %{amount: "99900"}}}

        assert_received {:patch, "https://sandbox-api.paddle.com/prices/pri_1",
                         %{status: "archived"}}
      end

      test "handles unlimited team members", %{conn: conn, user: user} do
        user |> subscribe_to_enterprise_plan(team_member_limit: :unlimited)
        lv = open_custom_plan(conn, team_of(user))

        html = render(lv)

        assert text_of_attr(html, ~s|input[name="enterprise_plan[team_member_limit]"]|, "value") ==
                 "unlimited"

        lv
        |> element(~s|form#save-plan|)
        |> render_change(%{
          "enterprise_plan" => %{
            "paddle_plan_id" => "1111",
            "billing_interval" => "yearly",
            "monthly_pageview_limit" => "20000000",
            "site_limit" => "1000",
            "team_member_limit" => "unlimited",
            "hourly_api_request_limit" => "1000"
          }
        })

        lv |> element("form#save-plan") |> render_submit()
        html = render(lv)
        assert text(html) =~ "Plan saved"
      end

      test "displays existing custom plan with edit button", %{conn: conn, user: user} do
        team = team_of(user)

        plan =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: "existing-plan-123",
            billing_interval: :yearly,
            monthly_pageview_limit: 5_000_000,
            site_limit: 200,
            team_member_limit: 25,
            hourly_api_request_limit: 2000,
            features: [Plausible.Billing.Feature.StatsAPI, Plausible.Billing.Feature.Funnels]
          )

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "billing"))
        html = render(lv)

        assert text(html) =~ "existing-plan-123"
        assert text(html) =~ "yearly"
        assert text(html) =~ "5,000,000"
        assert text(html) =~ "200"
        assert text(html) =~ "25"
        assert text(html) =~ "2,000"

        assert element_exists?(html, ~s|button[phx-click="edit-plan"][phx-value-id="#{plan.id}"]|)
      end

      test "displays existing custom Billing plan with edit button", %{conn: conn, user: user} do
        team = team_of(user)
        FunWithFlags.enable(:billing_subscriptions, for_actor: team)

        plan =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: "existing-plan-123",
            billing_product_id: "pro_123",
            billing_price_id: "pri_456",
            billing_interval: :yearly,
            monthly_pageview_limit: 5_000_000,
            site_limit: 200,
            team_member_limit: 25,
            hourly_api_request_limit: 2000,
            features: [Plausible.Billing.Feature.StatsAPI, Plausible.Billing.Feature.Funnels]
          )

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: "billing"))
        html = render(lv)

        assert text(html) =~ "existing-plan-123"
        assert text(html) =~ "pro_123"
        assert text(html) =~ "pri_456"
        assert text(html) =~ "yearly"
        assert text(html) =~ "5,000,000"
        assert text(html) =~ "200"
        assert text(html) =~ "25"
        assert text(html) =~ "2,000"

        assert element_exists?(html, ~s|button[phx-click="edit-plan"][phx-value-id="#{plan.id}"]|)
      end

      test "edit plan loads existing values into form", %{conn: conn, user: user} do
        team = team_of(user)

        plan =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: "edit-test-plan",
            billing_interval: :monthly,
            monthly_pageview_limit: 10_000_000,
            site_limit: 300,
            team_member_limit: 50,
            hourly_api_request_limit: 5000,
            features: [Plausible.Billing.Feature.StatsAPI, Plausible.Billing.Feature.Funnels]
          )

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))

        lv
        |> element(~s|button[phx-click="edit-plan"][phx-value-id="#{plan.id}"]|)
        |> render_click()

        html = render(lv)

        assert element_exists?(html, ~s|form#save-plan[phx-submit="update-plan"]|)

        assert text_of_attr(html, ~s|input[name="enterprise_plan[paddle_plan_id]"]|, "value") ==
                 "edit-test-plan"

        assert text_of_element(
                 html,
                 ~s|select[name="enterprise_plan[billing_interval]"] option[selected]|
               ) ==
                 "monthly"

        assert text_of_attr(
                 html,
                 ~s|input[name="enterprise_plan[monthly_pageview_limit]"]|,
                 "value"
               ) == "10000000"

        assert text_of_attr(html, ~s|input[name="enterprise_plan[site_limit]"]|, "value") == "300"

        assert text_of_attr(html, ~s|input[name="enterprise_plan[team_member_limit]"]|, "value") ==
                 "50"

        assert text_of_attr(
                 html,
                 ~s|input[name="enterprise_plan[hourly_api_request_limit]"]|,
                 "value"
               ) == "5000"

        assert element_exists?(
                 html,
                 ~s|input[name="enterprise_plan[features[]][stats_api]"][checked]|
               )

        assert element_exists?(
                 html,
                 ~s|input[name="enterprise_plan[features[]][funnels]"][checked]|
               )

        refute element_exists?(
                 html,
                 ~s|input[name="enterprise_plan[features[]][revenue_goals]"][checked]|
               )

        assert text(html) =~ "Update Plan"
        refute text(html) =~ "Save Custom Plan"
      end

      test "successfully updates existing plan", %{conn: conn, user: user} do
        team = team_of(user)

        plan =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: "original-plan",
            billing_interval: :monthly,
            monthly_pageview_limit: 1_000_000,
            site_limit: 100,
            team_member_limit: 10,
            hourly_api_request_limit: 1000,
            features: [Plausible.Billing.Feature.StatsAPI]
          )

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))

        lv
        |> element(~s|button[phx-click="edit-plan"][phx-value-id="#{plan.id}"]|)
        |> render_click()

        lv
        |> element(~s|form#save-plan|)
        |> render_change(%{
          "enterprise_plan" => %{
            "paddle_plan_id" => "original-plan",
            "billing_interval" => "yearly",
            "monthly_pageview_limit" => "15000000",
            "site_limit" => "500",
            "team_member_limit" => "100",
            "hourly_api_request_limit" => "8000",
            "features[]" => %{
              "stats_api" => "true",
              "funnels" => "true",
              "props" => "false",
              "revenue_goals" => "false",
              "site_segments" => "false",
              "site_annotations" => "false",
              "shared_links" => "false",
              "sites_api" => "false",
              "sso" => "false"
            }
          }
        })

        lv |> element("form#save-plan") |> render_submit()

        html = render(lv)
        assert text(html) =~ "Plan updated"

        updated_plan = Plausible.Repo.reload!(plan)
        assert updated_plan.paddle_plan_id == "original-plan"
        assert updated_plan.billing_interval == :yearly
        assert updated_plan.monthly_pageview_limit == 15_000_000
        assert updated_plan.site_limit == 500
        assert updated_plan.team_member_limit == 100
        assert updated_plan.hourly_api_request_limit == 8000

        feature_names = Enum.map(updated_plan.features, & &1.name())
        assert :stats_api in feature_names
        assert :funnels in feature_names
        refute :shared_links in feature_names

        refute element_exists?(html, ~s|form#save-plan|)

        assert text(html) =~ "original-plan"
        assert text(html) =~ "yearly"
        assert text(html) =~ "15,000,000"
        assert text(html) =~ "500"
        assert text(html) =~ "100"
        assert text(html) =~ "8,000"
      end

      test "updating the subscribed plan updates the team's hourly API limit", %{
        conn: conn,
        user: user
      } do
        subscribe_to_enterprise_plan(user, hourly_api_request_limit: 1000)
        team = team_of(user)
        plan = Plausible.Repo.get_by!(Plausible.Billing.EnterprisePlan, team_id: team.id)

        submit_hourly_api_request_limit(conn, team, plan, "8000")

        assert Plausible.Repo.reload!(team).hourly_api_request_limit == 8000
      end

      test "updating a plan the team is not subscribed to keeps the team's hourly API limit",
           %{conn: conn, user: user} do
        subscribe_to_enterprise_plan(user, hourly_api_request_limit: 1000)
        team = team_of(user)

        other_plan =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: "other-plan",
            hourly_api_request_limit: 1000
          )

        submit_hourly_api_request_limit(conn, team, other_plan, "8000")

        assert Plausible.Repo.reload!(team).hourly_api_request_limit ==
                 Plausible.Teams.Team.default_hourly_api_request_limit()
      end

      test "handles validation errors when updating plan", %{conn: conn, user: user} do
        team = team_of(user)

        plan =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: "valid-plan",
            billing_interval: :monthly,
            monthly_pageview_limit: 1_000_000,
            site_limit: 100,
            team_member_limit: 10,
            hourly_api_request_limit: 1000
          )

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))

        lv
        |> element(~s|button[phx-click="edit-plan"][phx-value-id="#{plan.id}"]|)
        |> render_click()

        lv
        |> element(~s|form#save-plan|)
        |> render_submit(%{
          "enterprise_plan" => %{
            "paddle_plan_id" => "valid-plan",
            "billing_interval" => "monthly",
            "monthly_pageview_limit" => "",
            "site_limit" => "100",
            "team_member_limit" => "10",
            "hourly_api_request_limit" => "1000"
          }
        })

        html = render(lv)

        assert text(html) =~ "Error updating plan"
        assert element_exists?(html, ~s|form#save-plan|)

        unchanged_plan = Plausible.Repo.reload!(plan)
        assert unchanged_plan.monthly_pageview_limit == 1_000_000
      end

      test "cancel edit returns to plan list", %{conn: conn, user: user} do
        team = team_of(user)

        plan = insert(:enterprise_plan, team: team)

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))

        lv
        |> element(~s|button[phx-click="edit-plan"][phx-value-id="#{plan.id}"]|)
        |> render_click()

        html = render(lv)
        assert element_exists?(html, ~s|form#save-plan|)

        lv |> element(~s|button[phx-click="hide-plan-form"]|) |> render_click()

        html = render(lv)
        refute element_exists?(html, ~s|form#save-plan|)
        assert element_exists?(html, ~s|button#new-custom-plan|)
      end

      test "multiple plans can be displayed and edited independently", %{conn: conn, user: user} do
        team = team_of(user)

        plan1 =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: "plan-1",
            monthly_pageview_limit: 1_000_000
          )

        plan2 =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: "plan-2",
            monthly_pageview_limit: 5_000_000
          )

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))
        html = render(lv)

        assert text(html) =~ "plan-1"
        assert text(html) =~ "plan-2"
        assert text(html) =~ "1,000,000"
        assert text(html) =~ "5,000,000"

        assert element_exists?(
                 html,
                 ~s|button[phx-click="edit-plan"][phx-value-id="#{plan1.id}"]|
               )

        assert element_exists?(
                 html,
                 ~s|button[phx-click="edit-plan"][phx-value-id="#{plan2.id}"]|
               )

        lv
        |> element(~s|button[phx-click="edit-plan"][phx-value-id="#{plan2.id}"]|)
        |> render_click()

        html = render(lv)

        assert text_of_attr(html, ~s|input[name="enterprise_plan[paddle_plan_id]"]|, "value") ==
                 "plan-2"

        assert text_of_attr(
                 html,
                 ~s|input[name="enterprise_plan[monthly_pageview_limit]"]|,
                 "value"
               ) == "5000000"
      end

      test "Billing plan product ID links to Paddle", %{conn: conn, user: user} do
        team = team_of(user)
        FunWithFlags.enable(:billing_subscriptions, for_actor: team)

        insert(:enterprise_plan,
          team: team,
          billing_product_id: "pro_123",
          billing_price_id: "pri_456"
        )

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))
        html = render(lv)

        assert html =~ "https://sandbox-vendors.paddle.com/products-v2/pro_123\""
      end

      test "Billing plan product and price ID are shown in the list", %{conn: conn, user: user} do
        team = team_of(user)
        FunWithFlags.enable(:billing_subscriptions, for_actor: team)

        _plan1 =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: "plan-1",
            billing_product_id: "pro_123",
            billing_price_id: "pri_456",
            monthly_pageview_limit: 1_000_000
          )

        _plan2 =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: "plan-2",
            monthly_pageview_limit: 5_000_000
          )

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))
        html = render(lv)

        assert text(html) =~ "plan-1"
        assert text(html) =~ "pro_123"
        assert text(html) =~ "pri_456"
        assert text(html) =~ "plan-2"
        assert text(html) =~ "1,000,000"
        assert text(html) =~ "5,000,000"
      end

      test "current plan is annotated and delete button is available", %{conn: conn, user: user} do
        team = team_of(user)

        user
        |> subscribe_to_enterprise_plan(
          team_member_limit: :unlimited,
          paddle_plan_id: "plan-current"
        )

        insert(:enterprise_plan,
          team: team,
          paddle_plan_id: "plan-another",
          monthly_pageview_limit: 1_000_000
        )

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))

        html = render(lv)

        current_selector = ~s|[data-test-id="plan-entry-plan-current"]|
        other_selector = ~s|[data-test-id="plan-entry-plan-another"]|

        assert element_exists?(html, current_selector)
        assert element_exists?(html, other_selector)

        current = text_of_element(html, current_selector)
        other = text_of_element(html, other_selector)

        assert current =~ "CURRENT"
        refute other =~ "CURRENT"

        refute element_exists?(
                 html,
                 ~s|button[phx-click="delete-plan"][data-test-id="delete-plan-plan-current"]|
               )

        assert element_exists?(
                 html,
                 ~s|button[phx-click="delete-plan"][data-test-id="delete-plan-plan-another"]|
               )
      end

      test "plan can be deleted", %{conn: conn, user: user} do
        team = team_of(user)

        user |> subscribe_to_enterprise_plan(team_member_limit: :unlimited)

        inactive_plan =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: "plan-another",
            monthly_pageview_limit: 1_000_000
          )

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))

        html = render(lv)

        assert element_exists?(html, ~s|[data-test-id="plan-entry-plan-another"]|)

        lv
        |> element(~s|button[phx-click="delete-plan"][data-test-id="delete-plan-plan-another"]|)
        |> render_click()

        html = render(lv)

        refute Plausible.Repo.get(Plausible.Billing.EnterprisePlan, inactive_plan.id)
        refute element_exists?(html, ~s|[data-test-id="plan-entry-plan-another"]|)
      end

      test "plan can be manually subscribed with a single confirmed click", %{
        conn: conn,
        user: user
      } do
        team = team_of(user)

        plan =
          insert(:enterprise_plan,
            team: team,
            paddle_plan_id: "plan-original",
            billing_interval: :yearly,
            monthly_pageview_limit: 1_000_000
          )

        {:ok, lv, html} = live(conn, open_team(team.id, tab: :billing))

        button = ~s|button[phx-click="manual-subscribe"][phx-value-id="#{plan.id}"]|
        assert element_exists?(html, button)
        assert text_of_attr(html, button, "data-confirm") =~ "outside of Paddle"
        refute element_exists?(html, "form#manual-subscribe")

        assert text(html) =~ "Subscription statusOn trial"

        lv |> element(button) |> render_click()

        flash = assert_redirect(lv, open_team(team.id, tab: :billing))
        assert flash["success"] == "Subscription created (manual)"

        {:ok, _lv, html} = live(conn, open_team(team.id, tab: :billing))

        plan = Plausible.Repo.reload!(plan)
        assert plan.paddle_plan_id == "manual-subscription"

        subscription = Plausible.Repo.get_by!(Plausible.Billing.Subscription, team_id: team.id)
        assert subscription.paddle_plan_id == plan.paddle_plan_id
        assert subscription.currency_code == "XXX"
        assert subscription.next_bill_amount == "-1"
        assert subscription.last_bill_date == Date.utc_today()
        assert subscription.next_bill_date == Date.shift(Date.utc_today(), year: 1)
        assert is_nil(subscription.paddle_subscription_id)

        assert text(html) =~ "Subscription statusActive"
        assert text(html) =~ "Subscription planManually billed enterprise"
        assert html =~ "MANUAL SUBSCRIPTION"
        refute element_exists?(html, button)

        assert text_of_element(html, ~s|[data-test-id="last-bill-date"]|) ==
                 PlausibleWeb.TextHelpers.format_date(subscription.last_bill_date)

        assert text_of_element(html, ~s|[data-test-id="next-bill-date"]|) ==
                 PlausibleWeb.TextHelpers.format_date(subscription.next_bill_date)
      end

      test "new plan can't be created while on a manual subscription", %{conn: conn, user: user} do
        team = team_of(user)
        plan = insert(:enterprise_plan, team: team, billing_interval: :yearly)
        {:ok, _} = Plausible.Billing.create_manual_subscription(team, plan)

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))

        lv |> element("button#new-custom-plan") |> render_click()
        html = render(lv)

        assert text(html) =~
                 "Creating a new plan is prohibited due to a manual subscription. Edit the existing enterprise plan instead."

        refute element_exists?(html, ~s|form[phx-submit="save-plan"]|)
      end

      test "only the latest plan can be manually subscribed to", %{conn: conn, user: user} do
        team = team_of(user)

        older_plan =
          insert(:enterprise_plan,
            team: team,
            inserted_at: NaiveDateTime.shift(NaiveDateTime.utc_now(), day: -1)
          )

        insert(:enterprise_plan, team: team)

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))

        lv
        |> element(~s|button[phx-click="manual-subscribe"][phx-value-id="#{older_plan.id}"]|)
        |> render_click()

        assert text(render(lv)) =~ "Only the latest enterprise plan can get a manual subscription"
        refute Plausible.Repo.get_by(Plausible.Billing.Subscription, team_id: team.id)
      end

      defp billing_plan_params() do
        %{
          "billing_interval" => "yearly",
          "monthly_pageview_limit" => "20000000",
          "site_limit" => "1000",
          "team_member_limit" => "30",
          "hourly_api_request_limit" => "1000",
          "features[]" => %{"stats_api" => "true"}
        }
      end

      defp stub_paddle_billing(test_pid) do
        Mox.stub(Plausible.HTTPClient.Mock, :post, fn url, _headers, params ->
          send(test_pid, {:post, url, params})

          id =
            if url == "https://sandbox-api.paddle.com/products", do: "pro_new", else: "pri_new"

          {:ok, paddle_response(%{"id" => id}, 201)}
        end)

        Mox.stub(Plausible.HTTPClient.Mock, :patch, fn url, _headers, params ->
          send(test_pid, {:patch, url, params})
          {:ok, paddle_response(%{"id" => url |> String.split("/") |> List.last()})}
        end)

        Mox.stub(Plausible.HTTPClient.Mock, :get, fn "https://sandbox-api.paddle.com/prices/" <>
                                                       id,
                                                     _headers ->
          {:ok,
           paddle_response(%{
             "id" => id,
             "unit_price" => %{"amount" => "108800", "currency_code" => "EUR"},
             "billing_cycle" => %{"interval" => "year", "frequency" => 1}
           })}
        end)
      end

      defp paddle_response(data, status \\ 200) do
        %Finch.Response{
          status: status,
          headers: [{"content-type", "application/json"}],
          body: %{"data" => data}
        }
      end

      defp open_custom_plan(conn, team) do
        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :billing))
        render(lv)
        lv |> element("button#new-custom-plan") |> render_click()
        lv
      end
    end

    describe "sso" do
      test "sso tab normally won't render", %{conn: conn, user: user} do
        team = team_of(user)
        {:ok, _lv, html} = live(conn, open_team(team.id))

        refute element_exists?(html, ~s|a[href="?tab=sso"]|)
      end

      test "tab renders when there's sso integration", %{conn: conn, user: user} do
        team = team_of(user)

        SSO.initiate_saml_integration(team)

        {:ok, _lv, html} = live(conn, open_team(team.id))

        assert element_exists?(html, ~s|a[href="?tab=sso"]|)
      end

      test "sso tab displays domains and policy/idp config", %{conn: conn, user: user} do
        team = team_of(user)

        integration = SSO.initiate_saml_integration(team)

        add_sso_domain(integration, "sso1.example.com")
        add_sso_domain(integration, "sso2.example.com")

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :sso))

        text = lv |> render() |> text()

        assert text =~ "sso1.example.com"
        assert text =~ "sso2.example.com"
        assert text =~ "configured? false"
        assert text =~ "sso_session_timeout_minutes 360"
      end

      test "delete domain", %{conn: conn, user: user} do
        team = team_of(user)
        integration = SSO.initiate_saml_integration(team)
        {:ok, domain} = add_sso_domain(integration, "sso1.example.com")
        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :sso))

        lv |> element("button#remove-sso-domain-#{domain.identifier}") |> render_click()
        refute render(lv) =~ "sso1.example.com"
      end

      test "deprovisioning users", %{conn: conn, user: user} do
        team = team_of(user) |> Plausible.Teams.complete_setup()
        integration = SSO.initiate_saml_integration(team)
        {:ok, sso_domain} = add_sso_domain(integration, "example.com")

        _sso_domain = verify_sso_domain(sso_domain)

        {:ok, :standard, team, user} =
          SSO.provision_user(%SSO.Identity{
            id: Ecto.UUID.generate(),
            integration_id: integration.identifier,
            name: user.name,
            email: user.email,
            expires_at: NaiveDateTime.add(NaiveDateTime.utc_now(:second), 6, :hour)
          })

        # need to re-authenticate for SSO to take effect
        {:ok, conn: conn} = log_in(%{user: user, conn: conn})

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :members))

        html = render(lv)

        assert text(html) =~ "SSO membership"
        lv |> element("#deprovision-sso-user-#{user.id}") |> render_click()

        assert Plausible.Repo.reload!(user).type == :standard
      end

      test "removing integration", %{conn: conn, user: user} do
        team = team_of(user)

        SSO.initiate_saml_integration(team)

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :sso))

        assert {:error, {:live_redirect, %{to: to}}} =
                 lv |> element("button#remove-sso-integration") |> render_click()

        assert to == ~p"/cs/teams/team/#{team.id}"
      end
    end

    describe "audit" do
      test "audit tab is present", %{conn: conn, user: user} do
        team = team_of(user)
        {:ok, _lv, html} = live(conn, open_team(team.id))
        assert element_exists?(html, ~s|a[href="?tab=audit"]|)
      end

      test "shows audit entries", %{conn: conn, user: user} do
        team = team_of(user)

        entry =
          %Plausible.Audit.Entry{
            name: "Reveal Test",
            entity: "Plausible.Teams.Team",
            entity_id: to_string(team.id),
            change: %{"foo" => "bar"},
            team_id: team.id,
            datetime: NaiveDateTime.utc_now()
          }
          |> Plausible.Repo.insert!()

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :audit))

        html = render(lv)

        assert html =~ "Reveal Test"

        html =
          lv
          |> element(~s|button[phx-click="reveal-audit-entry"][phx-value-id="#{entry.id}"]|)
          |> render_click()

        assert text_of_element(html, ~s|textarea|) == ~s|{ "foo": "bar" }|
      end

      test "shows audit entries when user id does not exists", %{conn: conn, user: user} do
        team = team_of(user)

        %Plausible.Audit.Entry{
          name: "Reveal Test",
          entity: "Plausible.Auth.User",
          entity_id: "666111",
          team_id: team.id,
          datetime: NaiveDateTime.utc_now(),
          user_id: 666_111,
          actor_type: :user
        }
        |> Plausible.Repo.insert!()

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :audit))

        text = lv |> render() |> text()

        assert text =~ "(N/A) (N/A)"
      end

      test "paginates audit entries", %{conn: conn, user: user} do
        team = team_of(user)

        now = NaiveDateTime.utc_now()

        for i <- 1..8 do
          %Plausible.Audit.Entry{
            name: "Entry (#{i})",
            entity: "Plausible.Teams.Team",
            entity_id: to_string(team.id),
            team_id: team.id,
            datetime: NaiveDateTime.shift(now, second: 8 - i)
          }
          |> Plausible.Repo.insert!()
        end

        {:ok, lv, _html} = live(conn, open_team(team.id, tab: :audit, limit: 3))
        text = lv |> render() |> text()

        for i <- 4..8, do: refute(text =~ "Entry (#{i})")
        for i <- 1..3, do: assert(text =~ "Entry (#{i})")

        lv |> element("button#next-page") |> render_click()
        text = lv |> render() |> text()

        for i <- 4..6, do: assert(text =~ "Entry (#{i})")
        for i <- 1..3, do: refute(text =~ "Entry (#{i})")
        for i <- 7..8, do: refute(text =~ "Entry (#{i})")

        lv |> element("button#prev-page") |> render_click()
        text = lv |> render() |> text()

        for i <- 4..8, do: refute(text =~ "Entry (#{i})")
        for i <- 1..3, do: assert(text =~ "Entry (#{i})")
      end
    end

    defp extract_domains(html) do
      domains =
        html
        |> find("tbody tr td:first-child a")
        |> Enum.map(&text/1)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))

      assert [_ | _] = domains
      domains
    end
  end
end
