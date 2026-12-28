defmodule Plausible.Stats.SamplingTest do
  use Plausible.DataCase, async: false

  on_ee do
    import Plausible.Stats.Sampling,
      only: [sample_rate: 1, fractional_sample_rate: 2, queried_duration_days: 1]

    alias Plausible.Stats.{DateTimeRange, QueryCore}

    @threshold Plausible.Stats.Sampling.default_sample_threshold()

    describe "&sample_rate/1" do
      @a_site_id 999_888
      @another_site_id 999_777

      setup do
        Plausible.IngestRepo.query!("truncate ingest_counters")
        on_exit(fn -> Plausible.IngestRepo.query!("truncate ingest_counters") end)
      end

      test "is nil without traffic" do
        assert sample_rate(%{create_query_core(30) | site_ids: [@a_site_id]}) == nil
      end

      test "is calculated from the traffic of the site" do
        insert_traffic(@a_site_id, @threshold * 5)

        assert sample_rate(%{create_query_core(30) | site_ids: [@a_site_id]}) == 0.2
      end

      test "is calculated from the total traffic of all sites" do
        insert_traffic(@a_site_id, @threshold * 2)
        insert_traffic(@another_site_id, @threshold * 8)

        query_core = %{create_query_core(30) | site_ids: [@a_site_id, @another_site_id]}

        assert sample_rate(query_core) == 0.1
      end
    end

    describe "&queried_duration_days/1" do
      test "handles 1 day range" do
        query_core = create_query_core(~D[2026-07-20], ~D[2026-07-20], ~N[2000-01-01 00:00:00])

        assert queried_duration_days(query_core) == 1
      end

      test "handles range in non-leap year" do
        query_core = create_query_core(~D[2025-01-01], ~D[2025-12-31], ~N[2000-01-01 00:00:00])

        assert queried_duration_days(query_core) == 365
      end

      test "handles range in leap year" do
        query_core = create_query_core(~D[2024-01-01], ~D[2024-12-31], ~N[2000-01-01 00:00:00])

        assert queried_duration_days(query_core) == 366
      end

      test "is clamped to the site's native stats start for a range extending beyond native stats start" do
        query_core = create_query_core(~D[2026-07-01], ~D[2026-07-10], ~N[2026-07-08 00:00:00])

        # Stats begin Jul 8, range ends Jul 10 -> Jul 8, 9, 10 = 3 days.
        assert queried_duration_days(query_core) == 3
      end
    end

    describe "&fractional_sample_rate/2 for date ranges of different lengths" do
      test "no traffic estimate" do
        assert fractional_sample_rate(nil, create_query_core(30)) == nil
      end

      test "scales sampling rate according to query duration" do
        for n <- [1, 100, 1000, 10_000, 100_000, 1_000_000, 7_000_000] do
          assert {n, fractional_sample_rate(n, create_query_core(1))} == {n, nil}
          assert {n, fractional_sample_rate(n, create_query_core(5))} == {n, nil}
          assert {n, fractional_sample_rate(n, create_query_core(10))} == {n, nil}
          assert {n, fractional_sample_rate(n, create_query_core(15))} == {n, nil}
          assert {n, fractional_sample_rate(n, create_query_core(30))} == {n, nil}
          assert {n, fractional_sample_rate(n, create_query_core(60))} == {n, nil}
          assert {n, fractional_sample_rate(n, create_query_core(100))} == {n, nil}
        end

        assert fractional_sample_rate(6_000_000, create_query_core(300)) == 0.17
        assert fractional_sample_rate(7_500_000, create_query_core(100)) == 0.4
        assert fractional_sample_rate(7_500_000, create_query_core(364)) == 0.11
        assert fractional_sample_rate(7_500_000, create_query_core(900)) == 0.04
        assert fractional_sample_rate(7_500_000, create_query_core(2900)) == 0.013

        assert fractional_sample_rate(@threshold * 2, create_query_core(30)) == nil
        assert fractional_sample_rate(@threshold * 2, create_query_core(60)) == 0.25
        assert fractional_sample_rate(@threshold * 2, create_query_core(100)) == 0.15

        assert fractional_sample_rate(@threshold * 5, create_query_core(1)) == nil
        assert fractional_sample_rate(@threshold * 5, create_query_core(5)) == nil
        assert fractional_sample_rate(@threshold * 5, create_query_core(10)) == nil
        assert fractional_sample_rate(@threshold * 5, create_query_core(15)) == 0.40
        assert fractional_sample_rate(@threshold * 5, create_query_core(30)) == 0.20
        assert fractional_sample_rate(@threshold * 5, create_query_core(60)) == 0.10
        assert fractional_sample_rate(@threshold * 5, create_query_core(100)) == 0.06

        assert fractional_sample_rate(@threshold * 15, create_query_core(2)) == nil
        assert fractional_sample_rate(@threshold * 15, create_query_core(5)) == 0.40
        assert fractional_sample_rate(@threshold * 15, create_query_core(10)) == 0.20
      end

      test "short durations" do
        assert fractional_sample_rate(@threshold * 15, create_query_core(1, unit: :hour)) == nil
      end

      test "very low sampling rate" do
        assert fractional_sample_rate(@threshold * 500, create_query_core(30)) == 0.013
      end

      @filter ["is", "event:name", ["pageview"]]
      test "scales sampling rate according to query filters (when sampling adjustments are enabled)" do
        assert fractional_sample_rate(@threshold * 50, create_query_core(30, filters: [])) ==
                 0.02

        assert fractional_sample_rate(
                 @threshold * 50,
                 create_query_core(30, filters: [@filter])
               ) == 0.08

        assert fractional_sample_rate(
                 @threshold * 50,
                 create_query_core(30, filters: [@filter, @filter])
               ) ==
                 0.32

        assert fractional_sample_rate(
                 @threshold * 50,
                 create_query_core(30, filters: [@filter, @filter, @filter])
               ) == 0.32

        assert fractional_sample_rate(
                 @threshold * 10,
                 create_query_core(30, filters: [@filter, @filter])
               ) ==
                 nil
      end
    end

    describe "&fractional_sample_rate/2 clamping" do
      test "a range starting before stats begin is treated as starting when stats begin" do
        stats_start = ~N[2026-01-01 00:00:00]
        range_end = ~D[2026-07-15]

        from_stats_start =
          fractional_sample_rate(
            @threshold,
            create_query_core(~D[2026-01-01], range_end, stats_start)
          )

        from_1970 =
          fractional_sample_rate(
            @threshold,
            create_query_core(~D[1970-01-01], range_end, stats_start)
          )

        from_2025 =
          fractional_sample_rate(
            @threshold,
            create_query_core(~D[2025-01-01], range_end, stats_start)
          )

        assert from_stats_start == 0.15
        assert from_1970 == from_stats_start
        assert from_2025 == from_stats_start
      end

      test "sample rate is correct if a site has ingested 30M events in the 3 days it has existed" do
        query_core = create_query_core(~D[2026-06-15], ~D[2026-07-15], ~N[2026-07-12 00:00:00])
        assert fractional_sample_rate(30_000_000, query_core) == 0.33
      end
    end

    defp insert_traffic(site_id, value) do
      Plausible.IngestRepo.insert_all(Plausible.Ingestion.Counters.Record, [
        %{
          site_id: site_id,
          domain: "#{site_id}.example.com",
          value: value,
          event_timebucket: DateTime.add(DateTime.utc_now(:second), -1, :day),
          metric: "buffered"
        }
      ])
    end

    defp create_query_core(duration, opts \\ []) do
      unit = Keyword.get(opts, :unit, :day)
      filters = Keyword.get(opts, :filters, [])

      first = DateTime.utc_now()
      last = DateTime.add(first, duration, unit)

      %QueryCore{
        site_ids: [],
        utc_time_range: DateTimeRange.new!(first, last),
        filters: filters,
        now: last,
        # A stats start well before the range, so nothing gets clamped.
        site_native_stats_start_at: ~N[2000-01-01 00:00:00],
        sample_rate: nil,
        timezone: "Etc/UTC",
        input_date_range: "irrelevant_here"
      }
    end

    defp create_query_core(first_date, last_date, native_stats_start_at) do
      utc_time_range = DateTimeRange.new!(first_date, last_date, "Etc/UTC")

      %QueryCore{
        site_ids: [],
        utc_time_range: utc_time_range,
        filters: [],
        now: utc_time_range.last,
        site_native_stats_start_at: native_stats_start_at,
        sample_rate: nil,
        timezone: "Etc/UTC",
        input_date_range: "irrelevant_here"
      }
    end
  end
end
