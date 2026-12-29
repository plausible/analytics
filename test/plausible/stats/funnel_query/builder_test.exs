defmodule Plausible.Stats.FunnelQuery.BuilderTest do
  use Plausible.DataCase, async: true

  @moduletag :ee_only

  on_ee do
    alias Plausible.{Funnels, Goals}
    alias Plausible.Stats.{DateTimeRange, FunnelQuery, QueryError}

    setup do
      user = new_user()
      site = new_site(owner: user, timezone: "Europe/Tallinn")
      {:ok, %{site: site, user: user, funnel: create_funnel(site)}}
    end

    test "builds a funnel query", %{site: site, funnel: funnel} do
      now = ~U[2026-01-15 12:00:00Z]

      assert {:ok, funnel_query} =
               FunnelQuery.Builder.build(
                 site,
                 [
                   funnel_id: funnel.id,
                   input_date_range: :day,
                   filters: [[:is, "visit:country", ["EE"]]],
                   now: now
                 ],
                 %{foo: "bar"}
               )

      funnel_id = funnel.id
      site_id = site.id

      assert %FunnelQuery{
               site_id: ^site_id,
               funnel: %{id: ^funnel_id},
               input_date_range: :day,
               filters: [[:is, "visit:country", ["EE"]]],
               timezone: "Europe/Tallinn",
               now: ^now,
               sample_rate: nil,
               comparison_utc_time_range: nil,
               debug_metadata: %{foo: "bar"}
             } = funnel_query

      assert funnel_query.utc_time_range ==
               DateTimeRange.new!(~U[2026-01-14 22:00:00Z], now)
    end

    test "builds the time range from relative_date", %{site: site, funnel: funnel} do
      assert {:ok, funnel_query} =
               FunnelQuery.Builder.build(site,
                 funnel_id: funnel.id,
                 input_date_range: :day,
                 relative_date: ~D[2025-06-01],
                 now: ~U[2026-01-15 12:00:00Z]
               )

      assert funnel_query.utc_time_range ==
               DateTimeRange.new!(~U[2025-05-31 21:00:00Z], ~U[2025-06-01 20:59:59Z])
    end

    test "builds a funnel query with an unsaved funnel", %{site: site} do
      {:ok, g1} = Goals.create(site, %{"page_path" => "/pricing"})
      {:ok, g2} = Goals.create(site, %{"event_name" => "Purchase"})

      unsaved_funnel =
        Funnels.ephemeral_definition(
          site,
          "Pricing to purchase",
          [%{"goal_id" => g1.id}, %{"goal_id" => g2.id}],
          allowed_goal_ids: [g1.id, g2.id]
        )

      assert {:ok, %FunnelQuery{funnel: ^unsaved_funnel}} =
               FunnelQuery.Builder.build(site, funnel: unsaved_funnel, input_date_range: :all)
    end

    test "sets revenue_available to true when the site has access to revenue goals", %{
      site: site,
      funnel: funnel
    } do
      assert {:ok, %FunnelQuery{revenue_available: true}} =
               FunnelQuery.Builder.build(site, funnel_id: funnel.id, input_date_range: :all)
    end

    test "sets revenue_available to false when the site does not have access to revenue goals", %{
      site: site,
      user: user,
      funnel: funnel
    } do
      site = Plausible.Repo.preload(site, :team)

      site.team
      |> Plausible.Teams.Team.end_trial()
      |> Plausible.Repo.update!()

      subscribe_to_enterprise_plan(user, features: [Plausible.Billing.Feature.Funnels])

      assert {:ok, %FunnelQuery{revenue_available: false}} =
               FunnelQuery.Builder.build(Plausible.Repo.reload!(site),
                 funnel_id: funnel.id,
                 input_date_range: :all
               )
    end

    test "builds the comparison time range", %{site: site, funnel: funnel} do
      assert {:ok, funnel_query} =
               FunnelQuery.Builder.build(site,
                 funnel_id: funnel.id,
                 input_date_range: {:date_range, ~D[2026-01-08], ~D[2026-01-14]},
                 include: %FunnelQuery.Include{compare: :previous_period},
                 now: ~U[2026-01-20 12:00:00Z]
               )

      assert funnel_query.comparison_utc_time_range ==
               DateTimeRange.new!(~U[2025-12-31 22:00:00Z], ~U[2026-01-07 21:59:59Z])
    end

    test "resolves segments in filters", %{site: site, funnel: funnel} do
      segment =
        insert(:segment,
          site: site,
          name: "Estonia",
          segment_data: %{"filters" => [["is", "visit:country", ["EE"]]]}
        )

      assert {:ok, %FunnelQuery{filters: [[:is, "visit:country", ["EE"]]]}} =
               FunnelQuery.Builder.build(site,
                 funnel_id: funnel.id,
                 input_date_range: :all,
                 filters: [[:is, "segment", [segment.id]]]
               )
    end

    test "returns an error for a funnel that does not exist", %{site: site} do
      assert {:error, %QueryError{code: :funnel_not_found, message: "Funnel not found."}} =
               FunnelQuery.Builder.build(site, funnel_id: 0, input_date_range: :all)
    end

    test "returns an error for a funnel of another site", %{site: site, user: user} do
      other_funnel = create_funnel(new_site(owner: user))

      assert {:error, %QueryError{code: :funnel_not_found}} =
               FunnelQuery.Builder.build(site, funnel_id: other_funnel.id, input_date_range: :all)
    end

    test "returns an error for a consolidated view", %{site: site} do
      new_site(team: site.team)
      consolidated_view = new_consolidated_view(site.team)

      assert {:error,
              %QueryError{
                code: :unavailable_for_consolidated_view,
                message: "Funnels are unavailable for a consolidated view."
              }} =
               FunnelQuery.Builder.build(consolidated_view, funnel_id: 0, input_date_range: :all)
    end

    for filters <- [
          [[:is, "event:goal", ["Signup"]]],
          [[:or, [[:is, "event:goal", ["Signup"]], [:is, "visit:country", ["EE"]]]]],
          [[:has_not_done, [:is, "event:goal", ["Signup"]]]]
        ] do
      test "returns an error for goal filters: #{inspect(filters)}", %{
        site: site,
        funnel: funnel
      } do
        assert {:error, %QueryError{code: :goal_filter, message: message}} =
                 FunnelQuery.Builder.build(site,
                   funnel_id: funnel.id,
                   input_date_range: :all,
                   filters: unquote(Macro.escape(filters))
                 )

        assert message == "Invalid filters. Funnels cannot be filtered by goals."
      end
    end

    test "returns an error for a goal filter in a segment", %{
      site: site,
      funnel: funnel
    } do
      segment =
        insert(:segment,
          site: site,
          name: "Signups",
          segment_data: %{"filters" => [["is", "event:goal", ["Signup"]]]}
        )

      assert {:error, %QueryError{code: :goal_filter}} =
               FunnelQuery.Builder.build(site,
                 funnel_id: funnel.id,
                 input_date_range: :all,
                 filters: [[:is, "segment", [segment.id]]]
               )
    end

    for filters <- [
          [[:is, "event:page", ["/"]]],
          [[:not, [:is, "event:page", ["/"]]]]
        ] do
      test "returns an error for page filters: #{inspect(filters)}", %{
        site: site,
        funnel: funnel
      } do
        assert {:error, %QueryError{code: :page_filter, message: message}} =
                 FunnelQuery.Builder.build(site,
                   funnel_id: funnel.id,
                   input_date_range: :all,
                   filters: unquote(Macro.escape(filters))
                 )

        assert message == "Invalid filters. Funnels cannot be filtered by pages."
      end
    end

    test "returns an error for a custom property filter without access to custom properties",
         %{site: site, user: user, funnel: funnel} do
      subscribe_to_enterprise_plan(user, features: [Plausible.Billing.Feature.Funnels])

      assert {:error, %QueryError{code: :feature_access, message: message}} =
               FunnelQuery.Builder.build(site,
                 funnel_id: funnel.id,
                 input_date_range: :all,
                 filters: [[:is, "event:props:author", ["John"]]]
               )

      assert message ==
               "The owner of this site does not have access to the custom properties feature."
    end

    test "returns an error for the case_sensitive modifier with a pattern operator", %{
      site: site,
      funnel: funnel
    } do
      assert {:error, %QueryError{code: :invalid_filters, message: message}} =
               FunnelQuery.Builder.build(site,
                 funnel_id: funnel.id,
                 input_date_range: :all,
                 filters: [[:matches, "visit:country", ["E.*"], %{case_sensitive: false}]]
               )

      assert message ==
               "Invalid filters. The case_sensitive modifier is not allowed with pattern operators ([:matches, \"visit:country\", [\"E.*\"], %{case_sensitive: false}])"
    end

    test "returns an error for a nested hostname filter", %{site: site, funnel: funnel} do
      assert {:error, %QueryError{code: :invalid_filters, message: message}} =
               FunnelQuery.Builder.build(site,
                 funnel_id: funnel.id,
                 input_date_range: :all,
                 filters: [
                   [:or, [[:is, "event:hostname", ["a.com"]], [:is, "visit:country", ["EE"]]]]
                 ]
               )

      assert message ==
               "Invalid filters. Dimension `event:hostname` can only be filtered at the top level."
    end

    test "returns an error for nested behavioral filters", %{site: site, funnel: funnel} do
      assert {:error, %QueryError{code: :invalid_filters, message: message}} =
               FunnelQuery.Builder.build(site,
                 funnel_id: funnel.id,
                 input_date_range: :all,
                 filters: [[:has_done, [:has_done, [:is, "event:name", ["Signup"]]]]]
               )

      assert message ==
               "Invalid filters. Behavioral filters (has_done, has_not_done) cannot be nested."
    end

    for date_range <- [:realtime, :realtime_30m] do
      test "returns an error for the #{date_range} date range", %{site: site, funnel: funnel} do
        assert {:error, %QueryError{code: :realtime_date_range, message: message}} =
                 FunnelQuery.Builder.build(site,
                   funnel_id: funnel.id,
                   input_date_range: unquote(date_range)
                 )

        assert message ==
                 "Invalid date_range. Funnels are not available for the realtime period."
      end
    end

    defp create_funnel(site) do
      {:ok, g1} = Goals.create(site, %{"page_path" => "/blog"})
      {:ok, g2} = Goals.create(site, %{"event_name" => "Signup"})

      {:ok, funnel} =
        Funnels.create(site, "Blog to signup", [%{"goal_id" => g1.id}, %{"goal_id" => g2.id}])

      funnel
    end
  end
end
