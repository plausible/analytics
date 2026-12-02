defmodule Plausible.Stats.FunnelQuery.DashboardParserTest do
  use Plausible.DataCase, async: true

  @moduletag :ee_only

  on_ee do
    alias Plausible.Stats.FunnelQuery
    alias Plausible.Stats.FunnelQuery.ParsedParams
    alias Plausible.Stats.QueryError

    @base_params %{
      "funnel_id" => 123,
      "date_range" => "28d",
      "relative_date" => nil,
      "filters" => []
    }

    test "parses the params" do
      now = ~U[2026-01-15 12:00:00Z]

      params = %{
        @base_params
        | "date_range" => ["2026-01-01", "2026-01-10"],
          "relative_date" => "2026-01-05",
          "filters" => [["is", "visit:country", ["EE"]]]
      }

      assert {:ok, parsed} = FunnelQuery.DashboardParser.parse(params, now: now)

      assert parsed == %ParsedParams{
               funnel_id: 123,
               input_date_range: {:date_range, ~D[2026-01-01], ~D[2026-01-10]},
               relative_date: ~D[2026-01-05],
               filters: [[:is, "visit:country", ["EE"]]],
               now: now
             }
    end

    test "accepts the realtime date ranges" do
      for {date_range, expected} <- [{"realtime", :realtime}, {"realtime_30m", :realtime_30m}] do
        params = %{@base_params | "date_range" => date_range}

        assert {:ok, %ParsedParams{input_date_range: ^expected}} =
                 FunnelQuery.DashboardParser.parse(params)
      end
    end

    test "rejects a funnel_id that is not an integer" do
      for funnel_id <- [nil, "123", 1.5] do
        params = %{@base_params | "funnel_id" => funnel_id}

        assert {:error, %QueryError{code: :invalid_funnel_id, message: message}} =
                 FunnelQuery.DashboardParser.parse(params)

        assert message == "Invalid funnel_id #{inspect(funnel_id)}"
      end
    end

    test "rejects an invalid date_range" do
      params = %{@base_params | "date_range" => "foo"}

      assert {:error, %QueryError{code: :invalid_date_range}} =
               FunnelQuery.DashboardParser.parse(params)
    end

    test "rejects an invalid relative_date" do
      params = %{@base_params | "relative_date" => "foo"}

      assert {:error, %QueryError{code: :invalid_relative_date}} =
               FunnelQuery.DashboardParser.parse(params)
    end

    test "rejects invalid filters" do
      params = %{@base_params | "filters" => [["is", "visit:country"]]}

      assert {:error, %QueryError{code: :invalid_filters}} =
               FunnelQuery.DashboardParser.parse(params)
    end

    test "parses valid include.compare and include.compare_match_day_of_week" do
      params =
        Map.put(@base_params, "include", %{
          "compare" => "previous_period",
          "compare_match_day_of_week" => true
        })

      assert {:ok, %ParsedParams{include: include}} = FunnelQuery.DashboardParser.parse(params)

      assert include == %FunnelQuery.Include{
               compare: :previous_period,
               compare_match_day_of_week: true
             }
    end

    test "rejects an invalid include.compare" do
      params = Map.put(@base_params, "include", %{"compare" => "foo"})

      assert {:error, %QueryError{code: :invalid_include, message: message}} =
               FunnelQuery.DashboardParser.parse(params)

      assert message == "Invalid include.compare '\"foo\"'"
    end
  end
end
