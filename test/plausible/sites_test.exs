defmodule Plausible.SitesTest do
  use Plausible.DataCase

  alias Plausible.Sites

  describe "create a site" do
    test "creates a site" do
      user = new_user()

      params = %{"domain" => "example.com", "timezone" => "Europe/London"}

      assert {:ok, %{site: %{domain: "example.com", timezone: "Europe/London"}}} =
               Sites.create(user, params)
    end

    test "creating a site sets `legacy_time_on_page_cutoff`" do
      user = new_user()

      params = %{"domain" => "example.com", "timezone" => "Europe/London"}

      assert {:ok, %{site: %{legacy_time_on_page_cutoff: ~D[1970-01-01]}}} =
               Sites.create(user, params)
    end

    @tag :ee_only
    test "updates team's locked state" do
      user = new_user(trial_expiry_date: Date.add(Date.utc_today(), -1), team: [locked: false])

      team = new_site(owner: user).team

      refute team.locked

      params = %{"domain" => "example.com", "timezone" => "Europe/London"}

      assert {:ok, %{site: %{domain: "example.com", timezone: "Europe/London"}}} =
               Sites.create(user, params, team)

      assert Repo.reload(team).locked
    end

    test "does not start a trial for pre-teams guest users without trial expiry date" do
      user = new_user() |> subscribe_to_growth_plan()
      new_site(owner: user)

      three_hundred_days_from_now = Date.shift(Date.utc_today(), day: 300)

      user
      |> team_of()
      |> Ecto.Changeset.change(
        trial_expiry_date: nil,
        accept_traffic_until: three_hundred_days_from_now
      )
      |> Plausible.Repo.update!()

      params = %{"domain" => "example.com", "timezone" => "Europe/London"}

      user = Plausible.Repo.reload!(user)

      assert {:ok, %{site: %{domain: "example.com", timezone: "Europe/London"}}} =
               Sites.create(user, params)

      team = user |> team_of() |> Repo.reload!()
      refute team.trial_expiry_date
      assert Date.compare(team.accept_traffic_until, three_hundred_days_from_now) == :eq
    end

    test "fails on invalid timezone" do
      user = insert(:user)

      params = %{"domain" => "example.com", "timezone" => "blah"}

      assert {:error, :site, %{errors: [timezone: {"is invalid", []}]}, %{}} =
               Sites.create(user, params)
    end

    test "fails for user owning more than one team without explicit pick" do
      user = new_user()
      _site1 = new_site(owner: user)
      site2 = new_site()
      add_member(site2.team, user: user, role: :owner)

      params = %{"domain" => "example.com", "timezone" => "Europe/London"}

      assert {:error, _, :multiple_teams, _} = Sites.create(user, params)
    end

    test "fails for user not being permitted to add sites in selected team" do
      user = new_user()
      site = new_site()
      viewer_team = site.team
      add_member(viewer_team, user: user, role: :viewer)
      other_site = new_site()
      other_team = other_site.team

      params = %{"domain" => "example.com", "timezone" => "Europe/London"}

      assert {:error, _, :permission_denied, _} = Sites.create(user, params, viewer_team)
      assert {:error, _, :permission_denied, _} = Sites.create(user, params, other_team)
    end

    test "succeeds for user being permitted to add sites in selected team" do
      user = new_user()
      viewer_site = new_site()
      viewer_team = viewer_site.team
      editor_site = new_site()
      editor_team = editor_site.team

      add_member(viewer_team, user: user, role: :viewer)
      add_member(editor_team, user: user, role: :editor)

      params = %{"domain" => "example.com", "timezone" => "Europe/London"}

      assert {:ok, %{site: site}} = Sites.create(user, params, editor_team)

      assert site.team_id == editor_team.id
    end
  end

  on_ee do
    describe "create a site - SSO user" do
      setup [:create_user, :create_team, :create_site, :setup_sso, :provision_sso_user]

      test "creates a site for SSO user in a setup team", %{user: user, team: team} do
        params = %{"domain" => "example.com", "timezone" => "Europe/London"}

        assert {:ok, %{site: %{domain: "example.com", timezone: "Europe/London"}}} =
                 Sites.create(user, params, team)
      end

      test "does not allow creating a site in SSO user's personal team", %{
        team: team,
        sso_integration: integration
      } do
        user = add_member(team, role: :editor)
        {:ok, personal_team} = Plausible.Teams.get_or_create(user)
        identity = new_identity(user.name, user.email, integration)
        {:ok, _, _, user} = Plausible.Auth.SSO.provision_user(identity)

        params = %{"domain" => "example.com", "timezone" => "Europe/London"}

        assert {:error, _, :permission_denied, _} = Sites.create(user, params, personal_team)
      end
    end
  end

  describe "ensure_stats_start_date" do
    test "is nil if site has no stats" do
      site = new_site()

      assert Sites.ensure_stats_start_date(site).stats_start_date == nil
    end

    test "is date if site does have stats" do
      site = new_site()

      populate_stats(site, [
        build(:pageview)
      ])

      assert Sites.ensure_stats_start_date(site).stats_start_date ==
               Plausible.Times.today(site.timezone)
    end

    test "memoizes value of start date" do
      site = new_site()

      assert site.stats_start_date == nil

      populate_stats(site, [
        build(:pageview)
      ])

      assert Sites.ensure_stats_start_date(site).stats_start_date ==
               Plausible.Times.today(site.timezone)

      assert Repo.reload!(site).stats_start_date == Plausible.Times.today(site.timezone)
    end

    test "advances onboarding_status to :first_pageview when stats are first discovered, in the returned site" do
      site = insert(:site, onboarding_status: :new_site)

      populate_stats(site, [build(:pageview)])

      updated_site = Sites.ensure_stats_start_date(site)

      assert updated_site.onboarding_status == :first_pageview
      assert Repo.reload!(site).onboarding_status == :first_pageview
    end

    test "does not regress :completed onboarding_status" do
      site = insert(:site, onboarding_status: :completed, stats_start_date: nil)

      populate_stats(site, [build(:pageview)])

      Sites.ensure_stats_start_date(site)

      assert Repo.reload!(site).onboarding_status == :completed
    end

    on_ee do
      test "resets consolidated view stats dates every time" do
        owner = new_user()
        new_site(owner: owner)
        new_site(owner: owner)
        team = team_of(owner)

        consolidated_view = new_consolidated_view(team)

        assert consolidated_view.stats_start_date == ~D[2000-01-01]
        assert Sites.ensure_stats_start_date(consolidated_view).stats_start_date == ~D[2000-01-01]

        new_site(team: team, native_stats_start_at: ~N[1999-01-01 12:00:00])

        assert Sites.ensure_stats_start_date(consolidated_view).stats_start_date ==
                 ~D[1999-01-01]
      end
    end
  end

  describe "native_stats_start_date" do
    test "is nil if site has no stats" do
      site = new_site()

      assert Sites.native_stats_start_date(site) == nil
    end

    test "is date if site does have stats" do
      site = new_site()

      populate_stats(site, [
        build(:pageview)
      ])

      assert Sites.native_stats_start_date(site) == Plausible.Times.today(site.timezone)
    end

    test "ignores imported stats" do
      site = new_site()
      insert(:site_import, site: site)

      assert Sites.native_stats_start_date(site) == nil
    end
  end

  describe "has_stats?" do
    test "is false if site has no stats" do
      site = new_site()

      refute Sites.has_stats?(site)
    end

    test "is true if site has stats" do
      site = new_site()

      populate_stats(site, [
        build(:pageview)
      ])

      assert Sites.has_stats?(site)
    end
  end

  describe "get_for_user/2" do
    @tag :ee_only
    test "get site for super_admin" do
      user1 = new_user()
      user2 = new_user()
      patch_env(:super_admin_user_ids, [user2.id])

      %{id: site_id, domain: domain} = new_site(owner: user1)
      assert %{id: ^site_id} = Sites.get_for_user(user1, domain)

      assert %{id: ^site_id} =
               Sites.get_for_user(user1, domain, roles: [:owner])

      assert is_nil(Sites.get_for_user(user2, domain))

      assert %{id: ^site_id} =
               Sites.get_for_user(user2, domain, roles: [:super_admin])
    end

    test "ignores consolidated site by default" do
      user = new_user()
      %{domain: domain} = new_site(owner: user, consolidated: true)
      refute Sites.get_for_user(user, domain)
      assert_raise(Ecto.NoResultsError, fn -> Sites.get_for_user!(user, domain) end)
    end

    test "includes consolidated site when explicitly requested" do
      user = new_user()
      %{domain: domain} = new_site(owner: user, consolidated: true)
      assert Sites.get_for_user(user, domain, include_consolidated?: true)
      assert Sites.get_for_user!(user, domain, include_consolidated?: true)
    end

    test "prioritizes exact domain match when two sites in the same team swapped domains" do
      user = new_user()
      site_a = new_site(owner: user)
      site_b = new_site(owner: user)
      original_domain_a = site_a.domain
      original_domain_b = site_b.domain

      # Domains can't be swapped in a single update per site due to the
      # unique constraint on `domain`, so a temporary value is used as
      # a stepping stone, same as a real swap performed via 3 separate
      # domain changes would produce.
      site_b =
        site_b
        |> change(domain: "swap-temp.example.com", domain_changed_from: original_domain_b)
        |> Repo.update!()

      site_a =
        site_a
        |> change(domain: original_domain_b, domain_changed_from: original_domain_a)
        |> Repo.update!()

      site_b
      |> change(domain: original_domain_a, domain_changed_from: original_domain_b)
      |> Repo.update!()

      # site_a now holds site_b's original domain, and site_b's
      # domain_changed_from also equals that same domain, so a naive
      # query for it would match both sites.
      assert %{id: id} = Sites.get_for_user!(user, original_domain_b)
      assert id == site_a.id

      assert %{id: id} = Sites.get_for_user!(user, original_domain_a)
      assert id == site_b.id
    end
  end

  describe "for_team_query/1" do
    test "lists the team's regular sites, newest first" do
      user = new_user()
      older = new_site(owner: user)
      newer = new_site(owner: user)
      new_site(owner: user, consolidated: true)
      new_site()

      ids = team_of(user) |> Sites.for_team_query() |> Repo.all() |> Enum.map(& &1.id)
      assert ids == [newer.id, older.id]
    end
  end

  describe "for_user_query/2" do
    test "lists sites in all teams by the team role or, for a guest, the guest role" do
      user = new_user()
      own = new_site(owner: user)

      viewer_site = new_site()
      add_member(viewer_site.team, user: user, role: :viewer)

      guest_site = new_site()
      add_guest(guest_site, user: user, role: :editor)
      new_site(team: guest_site.team)

      ids = fn roles ->
        user |> Sites.for_user_query(roles) |> Repo.all() |> Enum.map(& &1.id)
      end

      assert ids.([:owner, :admin, :editor, :billing, :viewer]) ==
               [guest_site.id, viewer_site.id, own.id]

      assert ids.([:viewer]) == [viewer_site.id]
      assert ids.([:owner, :editor]) == [guest_site.id, own.id]
    end
  end

  describe "get_for_team/3" do
    test "gets the team's site by its current or previous domain" do
      user = new_user()
      site = new_site(owner: user, domain_changed_from: "old.example.com")

      assert Sites.get_for_team(team_of(user), site.domain).id == site.id
      assert Sites.get_for_team(team_of(user), "old.example.com").id == site.id
    end

    test "prefers the site that has the domain now" do
      user = new_user()
      new_site(owner: user, domain: "new.example.com", domain_changed_from: "example.com")
      current = new_site(owner: user, domain: "example.com")

      assert Sites.get_for_team(team_of(user), "example.com").id == current.id
    end

    test "does not get a site of another team" do
      user = new_user()
      new_site(owner: user)

      refute Sites.get_for_team(team_of(user), new_site().domain)
    end

    on_ee do
      test "leaves out consolidated views, unless asked" do
        user = new_user()
        new_site(owner: user)
        new_site(owner: user)
        consolidated_view = new_consolidated_view(team_of(user))

        refute Sites.get_for_team(team_of(user), consolidated_view.domain)

        assert Sites.get_for_team(team_of(user), consolidated_view.domain,
                 include_consolidated?: true
               ).id == consolidated_view.id
      end
    end
  end

  describe "get_with_team_and_roles/3" do
    test "gets the site by its domain, with its team, subscription and the user's role" do
      user = new_user()
      site = new_site(owner: user)

      assert {found, :owner, nil} = Sites.get_with_team_and_roles(site.domain, user)
      assert found.id == site.id
      assert found.team.id == site.team_id
      refute match?(%Ecto.Association.NotLoaded{}, found.team.subscription)
    end

    test "gets the site by its previous domain" do
      user = new_user()
      site = new_site(owner: user, domain_changed_from: "old.example.com")

      assert {found, :owner, nil} = Sites.get_with_team_and_roles("old.example.com", user)
      assert found.id == site.id
    end

    test "prefers the site that has the domain now over one that had it before" do
      user = new_user()
      new_site(owner: user, domain: "new.example.com", domain_changed_from: "example.com")
      current = new_site(owner: user, domain: "example.com")

      assert {found, _, _} = Sites.get_with_team_and_roles("example.com", user)
      assert found.id == current.id
    end

    test "gets the guest role on the site" do
      user = new_user()
      site = new_site()
      add_guest(site, user: user, role: :editor)

      assert {_, :guest, :editor} = Sites.get_with_team_and_roles(site.domain, user)
    end

    test "does not get a guest role on another site of the same team" do
      user = new_user()
      site = new_site()
      add_guest(site, user: user, role: :editor)
      other = new_site(team: site.team)

      assert {_, :guest, nil} = Sites.get_with_team_and_roles(other.domain, user)
    end

    test "gets a site the user has no role on, without roles" do
      site = new_site()
      assert {found, nil, nil} = Sites.get_with_team_and_roles(site.domain, new_user())
      assert found.id == site.id
    end

    test "gets nothing for an unknown domain" do
      refute Sites.get_with_team_and_roles("unknown.example.com", new_user())
    end

    on_ee do
      test "leaves out consolidated views, unless asked" do
        user = new_user()
        new_site(owner: user)
        new_site(owner: user)
        consolidated_view = new_consolidated_view(team_of(user))

        refute Sites.get_with_team_and_roles(consolidated_view.domain, user)

        assert {found, :owner, nil} =
                 Sites.get_with_team_and_roles(consolidated_view.domain, user,
                   include_consolidated?: true
                 )

        assert found.id == consolidated_view.id
      end
    end
  end

  describe "toggle_pin/2" do
    test "billing role team member can pin a site" do
      owner = new_user()
      site = new_site(owner: owner)
      team = site.team |> Plausible.Teams.complete_setup()
      billing_user = add_member(team, role: :billing)

      assert {:ok, preference} = Sites.toggle_pin(billing_user, site)
      assert preference.pinned_at
    end

    test "billing role team member can unpin a site" do
      owner = new_user()
      site = new_site(owner: owner)
      team = site.team |> Plausible.Teams.complete_setup()
      billing_user = add_member(team, role: :billing)

      {:ok, pref} = Sites.toggle_pin(billing_user, site)
      pinned_site = %{site | pinned_at: pref.pinned_at}

      assert {:ok, preference} = Sites.toggle_pin(billing_user, pinned_site)
      refute preference.pinned_at
    end
  end
end
