defmodule Plausible.Teams.MembershipsTest do
  use Plausible.DataCase, async: true
  use Plausible.Teams.Test

  alias Plausible.Teams

  describe "get_with_team_and_subscription/2" do
    test "gets the membership with the team and its subscription loaded" do
      owner = new_user()
      team = owner |> subscribe_to_growth_plan() |> team_of()
      viewer = add_member(team, role: :viewer)

      assert {:ok, membership} = Teams.Memberships.get_with_team_and_subscription(team.id, viewer)
      assert membership.role == :viewer
      assert membership.team.id == team.id
      assert %Plausible.Billing.Subscription{} = membership.team.subscription
    end

    test "loads a nil subscription for a team without one" do
      user = new_user()
      team = team_of(user) || new_site(owner: user).team

      assert {:ok, membership} = Teams.Memberships.get_with_team_and_subscription(team.id, user)
      assert membership.team.subscription == nil
    end

    test "refuses a user who is not a member of the team" do
      team = new_site().team

      assert Teams.Memberships.get_with_team_and_subscription(team.id, new_user()) ==
               {:error, :not_a_member}
    end
  end
end
