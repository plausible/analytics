defmodule Plausible.PendingStatsDeletionsTest do
  use Plausible.DataCase, async: true

  alias Plausible.PendingStatsDeletion
  alias Plausible.PendingStatsDeletions

  describe "store/2" do
    test "creates a record for the site" do
      site = new_site()

      assert {:ok, %PendingStatsDeletion{} = pending_deletion} = PendingStatsDeletions.store(site)

      assert pending_deletion.site_id == site.id
      assert pending_deletion.reason == :user_request

      assert Repo.get_by(PendingStatsDeletion, site_id: site.id) == pending_deletion
    end

    test "stores a record even if the site has no stats" do
      site = new_site()

      assert {:ok, %PendingStatsDeletion{}} = PendingStatsDeletions.store(site)

      assert Repo.get_by(PendingStatsDeletion, site_id: site.id)
    end

    test "defaults reason to :user_request" do
      site = new_site()

      assert {:ok, pending_deletion} = PendingStatsDeletions.store(site)
      assert pending_deletion.reason == :user_request
    end

    test "accepts an explicit reason" do
      site = new_site()

      assert {:ok, pending_deletion} = PendingStatsDeletions.store(site, :user_request)
      assert pending_deletion.reason == :user_request
    end
  end

  describe "batch/0" do
    test "returns an empty batch when there are no pending stats deletions" do
      assert PendingStatsDeletions.batch() == []
    end

    test "returns the distinct site_ids" do
      insert(:pending_stats_deletion, site_id: 1, reason: :user_request)
      insert(:pending_stats_deletion, site_id: 1, reason: :user_request)
      insert(:pending_stats_deletion, site_id: 2, reason: :user_request)

      assert PendingStatsDeletions.batch() == [1, 2]
    end

    test "returns site_ids regardless of reason" do
      insert(:pending_stats_deletion, site_id: 1, reason: :user_request)
      insert(:pending_stats_deletion, site_id: 2, reason: :expired_trial)
      insert(:pending_stats_deletion, site_id: 3, reason: :churned_subscription)

      assert PendingStatsDeletions.batch() == [1, 2, 3]
    end
  end

  describe "clear/1" do
    test "removes records for the given site_ids, regardless of reason" do
      insert(:pending_stats_deletion, site_id: 1, reason: :user_request)
      insert(:pending_stats_deletion, site_id: 2, reason: :expired_trial)
      insert(:pending_stats_deletion, site_id: 3, reason: :churned_subscription)

      assert {2, nil} = PendingStatsDeletions.clear([1, 2])

      assert PendingStatsDeletions.batch() == [3]
    end

    test "removes all matching records regardless of how many accumulated for a site" do
      insert(:pending_stats_deletion, site_id: 1, reason: :user_request)
      insert(:pending_stats_deletion, site_id: 1, reason: :user_request)

      assert {2, nil} = PendingStatsDeletions.clear([1])
      assert PendingStatsDeletions.batch() == []
    end

    test "does not query the database when given an empty batch of site_ids" do
      insert(:pending_stats_deletion, site_id: 1, reason: :user_request)

      assert {0, nil} = PendingStatsDeletions.clear([])
      assert Repo.get_by(PendingStatsDeletion, site_id: 1)
    end
  end
end
