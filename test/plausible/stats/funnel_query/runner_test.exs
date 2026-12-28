defmodule Plausible.Stats.FunnelQuery.RunnerTest do
  use Plausible.DataCase, async: true

  @moduletag :ee_only

  on_ee do
    alias Plausible.{Funnels, Goals}
    alias Plausible.Stats.FunnelQuery

    describe "after a middle goal step is deleted" do
      test "counts the visitors of the steps after it" do
        site = new_site()
        {:ok, g1} = Goals.create(site, %{"page_path" => "/a"})
        {:ok, g2} = Goals.create(site, %{"page_path" => "/b"})
        {:ok, g3} = Goals.create(site, %{"page_path" => "/c"})
        {:ok, g4} = Goals.create(site, %{"page_path" => "/d"})

        {:ok, funnel} =
          Funnels.create(site, "Funnel", Enum.map([g1, g2, g3, g4], &%{"goal_id" => &1.id}))

        :ok = Goals.delete(g2.id, site)

        populate_stats(site, [
          build(:pageview, user_id: 1, pathname: "/a", timestamp: relative_time(minute: -3)),
          build(:pageview, user_id: 1, pathname: "/c", timestamp: relative_time(minute: -2)),
          build(:pageview, user_id: 2, pathname: "/a", timestamp: relative_time(minute: -3))
        ])

        assert run(site, funnel).results == %{
                 all_visitors: 2,
                 steps: [
                   %{
                     name: "Visit /a",
                     visitors: 2,
                     conversion_rate: 100.0,
                     conversion_rate_step: 100.0,
                     dropoff: 0
                   },
                   %{
                     name: "Visit /c",
                     visitors: 1,
                     conversion_rate: 50.0,
                     conversion_rate_step: 50.0,
                     dropoff: 1
                   },
                   %{
                     name: "Visit /d",
                     visitors: 0,
                     conversion_rate: 0.0,
                     conversion_rate_step: 0.0,
                     dropoff: 1
                   }
                 ]
               }
      end

      test "reports the revenue of a revenue step after it" do
        site = new_site()
        {:ok, g1} = Goals.create(site, %{"page_path" => "/a"})
        {:ok, g2} = Goals.create(site, %{"page_path" => "/b"})
        {:ok, g3} = Goals.create(site, %{"page_path" => "/c"})
        {:ok, purchase} = Goals.create(site, %{"event_name" => "Purchase", "currency" => "USD"})

        {:ok, funnel} =
          Funnels.create(
            site,
            "Funnel",
            Enum.map([g1, g2, g3, purchase], &%{"goal_id" => &1.id})
          )

        :ok = Goals.delete(g2.id, site)

        populate_stats(site, [
          build(:pageview, user_id: 1, pathname: "/a", timestamp: relative_time(minute: -3)),
          build(:pageview, user_id: 1, pathname: "/c", timestamp: relative_time(minute: -2)),
          build(:event,
            name: "Purchase",
            user_id: 1,
            revenue_reporting_amount: Decimal.new("100"),
            revenue_reporting_currency: "USD",
            timestamp: relative_time(minute: -1)
          ),
          build(:pageview, user_id: 2, pathname: "/a", timestamp: relative_time(minute: -3))
        ])

        assert %{
                 name: "Purchase",
                 visitors: 1,
                 revenue: %{long: "$100.00"},
                 revenue_per_visitor: %{long: "$100.00"}
               } = List.last(run(site, funnel).results.steps)
      end
    end

    defp run(site, funnel) do
      {:ok, funnel_query} =
        FunnelQuery.Builder.build(site, funnel_id: funnel.id, input_date_range: :all)

      FunnelQuery.Runner.run(site, funnel_query)
    end
  end
end
