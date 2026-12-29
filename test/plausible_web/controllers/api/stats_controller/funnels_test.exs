defmodule PlausibleWeb.Api.StatsController.FunnelsTest do
  use PlausibleWeb.ConnCase, async: true
  @moduletag :ee_only

  on_ee do
    @user_id Enum.random(1000..9999)
    @other_user_id @user_id + 1

    @build_funnel_with [
      {"page_path", "/blog/announcement"},
      {"event_name", "Signup"},
      {"page_path", "/cart/add/product"},
      {"event_name", "Purchase"}
    ]

    describe "POST /api/stats/:domain/query/funnel - default" do
      setup [:create_user, :log_in, :create_site]

      test "date_range=day without a relative_date is today in the site's timezone", %{
        conn: conn,
        user: user
      } do
        now = ~U[2026-01-15 23:30:00Z]
        # In Tallinn (UTC+2), it is already 2026-01-16.
        site = new_site(owner: user, timezone: "Europe/Tallinn")

        {:ok, funnel} = setup_funnel(site, @build_funnel_with)

        populate_stats(site, [
          build(:pageview,
            pathname: "/blog/announcement",
            user_id: @user_id,
            # 2026-01-16 00:30:00 in Tallinn -- in range
            timestamp: ~N[2026-01-15 22:30:00]
          ),
          build(:pageview,
            pathname: "/another-page",
            user_id: @other_user_id,
            # 2026-01-15 23:30:00 in Tallinn -- not in range
            timestamp: ~N[2026-01-15 21:30:00]
          )
        ])

        resp =
          conn
          |> Plug.Conn.put_private(:now, now)
          |> query_funnel(site, funnel.id, %{"date_range" => "day"})
          |> json_response(200)

        assert %{"results" => %{"all_visitors" => 1, "steps" => [%{"visitors" => 1} | _]}} =
                 resp
      end

      test "computes funnel for a day", %{conn: conn, site: site} do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with)

        populate_stats(site, [
          build(:pageview, pathname: "/some/irrelevant", user_id: 9_999_999),
          build(:pageview, pathname: "/blog/announcement", user_id: @user_id),
          build(:pageview, pathname: "/blog/announcement", user_id: @other_user_id),
          build(:event, name: "Signup", user_id: @user_id),
          build(:event, name: "Signup", user_id: @other_user_id),
          build(:pageview, pathname: "/cart/add/product", user_id: @user_id),
          build(:event, name: "Purchase", user_id: @user_id)
        ])

        resp =
          conn
          |> query_funnel(site, funnel.id, %{"date_range" => "day"})
          |> json_response(200)

        refute Map.has_key?(resp, "comparison_results")

        assert %{
                 "query" => %{"funnel" => %{"name" => "Test funnel", "type" => "sequential"}},
                 "results" => %{
                   "all_visitors" => 3,
                   "steps" => [
                     %{
                       "conversion_rate" => 100.0,
                       "conversion_rate_step" => 66.67,
                       "dropoff" => 1,
                       "name" => "Visit /blog/announcement",
                       "visitors" => 2
                     },
                     %{
                       "conversion_rate" => 100.0,
                       "conversion_rate_step" => 100.0,
                       "dropoff" => 0,
                       "name" => "Signup",
                       "visitors" => 2
                     },
                     %{
                       "conversion_rate" => 50.0,
                       "conversion_rate_step" => 50.0,
                       "dropoff" => 1,
                       "name" => "Visit /cart/add/product",
                       "visitors" => 1
                     },
                     %{
                       "conversion_rate" => 50.0,
                       "conversion_rate_step" => 100.0,
                       "dropoff" => 0,
                       "name" => "Purchase",
                       "visitors" => 1
                     }
                   ]
                 }
               } = resp
      end

      test "computes a strict-order funnel for a day", %{conn: conn, site: site} do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with, funnel_type: :strict)

        populate_stats(site, [
          build(:pageview, pathname: "/blog/announcement", user_id: @user_id),
          build(:event, name: "Signup", user_id: @user_id)
        ])

        resp =
          conn
          |> query_funnel(site, funnel.id, %{"date_range" => "day"})
          |> json_response(200)

        assert %{
                 "query" => %{"funnel" => %{"name" => "Test funnel", "type" => "strict"}},
                 "results" => %{"all_visitors" => 1, "steps" => steps}
               } = resp

        assert Enum.at(steps, 0)["visitors"] == 1
        assert Enum.at(steps, 1)["visitors"] == 1
        assert Enum.at(steps, 2)["visitors"] == 0
        assert Enum.at(steps, 3)["visitors"] == 0
      end

      test "computes a flexible funnel for a day", %{conn: conn, site: site} do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with, funnel_type: :flexible)

        populate_stats(site, [
          build(:pageview, pathname: "/blog/announcement", user_id: @user_id),
          build(:event, name: "Purchase", user_id: @user_id)
        ])

        resp =
          conn
          |> query_funnel(site, funnel.id, %{"date_range" => "day"})
          |> json_response(200)

        assert %{
                 "query" => %{"funnel" => %{"name" => "Test funnel", "type" => "flexible"}},
                 "results" => %{"all_visitors" => 1, "steps" => steps}
               } = resp

        assert Enum.at(steps, 0)["visitors"] == 1
        assert Enum.at(steps, 1)["visitors"] == 0
        assert Enum.at(steps, 2)["visitors"] == 0

        assert %{"visitors" => 1, "conversion_rate_step" => 100.0, "dropoff" => 0} =
                 Enum.at(steps, 3)
      end

      test "404 for unknown funnel", %{site: site, conn: conn} do
        resp =
          conn
          |> query_funnel(site, 122_873, %{"date_range" => "day"})
          |> json_response(404)

        assert resp == %{"error" => "Funnel not found"}
      end

      test "400 for bad funnel ID", %{site: site, conn: conn} do
        resp =
          conn
          |> query_funnel(site, "foobar", %{"date_range" => "day"})
          |> json_response(400)

        assert resp == %{"error" => ~s(Invalid funnel_id "foobar")}
      end

      test "computes all-time funnel with filters", %{conn: conn, user: user} do
        site = new_site(stats_start_date: ~D[2020-01-01], owner: user)
        {:ok, funnel} = setup_funnel(site, @build_funnel_with)

        populate_stats(site, [
          build(:pageview, pathname: "/blog/announcement", user_id: @user_id),
          build(:pageview,
            pathname: "/blog/announcement",
            user_id: @other_user_id,
            timestamp: ~N[2021-01-01 12:00:00],
            utm_medium: "social"
          ),
          build(:event, name: "Signup", user_id: @user_id),
          build(:event,
            name: "Signup",
            user_id: @other_user_id,
            timestamp: ~N[2021-01-01 12:01:00],
            utm_medium: "social"
          ),
          build(:pageview, pathname: "/cart/add/product", user_id: @user_id),
          build(:event, name: "Purchase", user_id: @user_id)
        ])

        resp =
          conn
          |> query_funnel(site, funnel.id, %{
            "date_range" => "all",
            "filters" => [["is", "visit:utm_medium", ["social"]]]
          })
          |> json_response(200)

        assert %{
                 "query" => %{"funnel" => %{"name" => "Test funnel"}},
                 "results" => %{
                   "all_visitors" => 1,
                   "steps" => [
                     %{
                       "conversion_rate" => 100.0,
                       "conversion_rate_step" => 100.0,
                       "dropoff" => 0,
                       "name" => "Visit /blog/announcement",
                       "visitors" => 1
                     },
                     %{
                       "conversion_rate" => 100.0,
                       "conversion_rate_step" => 100.0,
                       "dropoff" => 0,
                       "name" => "Signup",
                       "visitors" => 1
                     },
                     %{
                       "conversion_rate" => +0.0,
                       "conversion_rate_step" => +0.0,
                       "dropoff" => 1,
                       "name" => "Visit /cart/add/product",
                       "visitors" => 0
                     },
                     %{
                       "conversion_rate" => +0.0,
                       "conversion_rate_step" => +0.0,
                       "dropoff" => 0,
                       "name" => "Purchase",
                       "visitors" => 0
                     }
                   ]
                 }
               } = resp
      end

      test "computes an empty funnel", %{conn: conn, site: site} do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with)

        resp =
          conn
          |> query_funnel(site, funnel.id, %{"date_range" => "day"})
          |> json_response(200)

        assert %{
                 "query" => %{"funnel" => %{"name" => "Test funnel"}},
                 "results" => %{
                   "all_visitors" => 0,
                   "steps" => [
                     %{
                       "conversion_rate" => +0.0,
                       "conversion_rate_step" => +0.0,
                       "dropoff" => 0,
                       "name" => "Visit /blog/announcement",
                       "visitors" => 0
                     },
                     %{
                       "conversion_rate" => +0.0,
                       "conversion_rate_step" => +0.0,
                       "dropoff" => 0,
                       "name" => "Signup",
                       "visitors" => 0
                     },
                     %{
                       "conversion_rate" => +0.0,
                       "conversion_rate_step" => +0.0,
                       "dropoff" => 0,
                       "name" => "Visit /cart/add/product",
                       "visitors" => 0
                     },
                     %{
                       "conversion_rate" => +0.0,
                       "conversion_rate_step" => +0.0,
                       "dropoff" => 0,
                       "name" => "Purchase",
                       "visitors" => 0
                     }
                   ]
                 }
               } = resp
      end

      test "returns HTTP 402 when site owner is on a growth plan", %{
        conn: conn,
        user: user,
        site: site
      } do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with)
        subscribe_to_growth_plan(user)

        resp =
          conn
          |> query_funnel(site, funnel.id, %{"date_range" => "day"})
          |> json_response(402)

        assert %{
                 "error" =>
                   "Funnels and user journeys is part of the Plausible Business plan. To get access to this feature, please upgrade your account."
               } == resp
      end
    end

    describe "POST /api/stats/:domain/query/funnel - comparisons" do
      setup [:create_user, :log_in, :create_site]

      @comparison_stats [
        # 2021-01-02: one visitor reaches Signup
        {"/blog/announcement", @user_id, ~N[2021-01-02 12:00:00]},
        {"Signup", @user_id, ~N[2021-01-02 12:01:00]},
        # 2021-01-01: two visitors enter, one reaches Signup
        {"/blog/announcement", @user_id, ~N[2021-01-01 12:00:00]},
        {"/blog/announcement", @other_user_id, ~N[2021-01-01 13:00:00]},
        {"Signup", @other_user_id, ~N[2021-01-01 13:01:00]}
      ]

      defp populate_comparison_stats(site) do
        populate_stats(
          site,
          Enum.map(@comparison_stats, fn
            {"/" <> _ = pathname, user_id, timestamp} ->
              build(:pageview, pathname: pathname, user_id: user_id, timestamp: timestamp)

            {name, user_id, timestamp} ->
              build(:event, name: name, user_id: user_id, timestamp: timestamp)
          end)
        )
      end

      test "gives no comparison without a comparison param", %{conn: conn, site: site} do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with)
        populate_comparison_stats(site)

        resp =
          conn
          |> query_funnel(site, funnel.id, %{
            "date_range" => "day",
            "relative_date" => "2021-01-02"
          })
          |> json_response(200)

        refute Map.has_key?(resp, "comparison_results")
        refute Map.has_key?(resp["query"], "comparison_date_range")
        assert resp["query"]["date_range"] == ["2021-01-02T00:00:00Z", "2021-01-02T23:59:59Z"]
      end

      test "compares against the previous period", %{conn: conn, site: site} do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with)
        populate_comparison_stats(site)

        resp =
          conn
          |> query_funnel(site, funnel.id, %{
            "date_range" => "day",
            "relative_date" => "2021-01-02",
            "include" => %{"compare" => "previous_period"}
          })
          |> json_response(200)

        assert %{
                 "query" => %{
                   "date_range" => ["2021-01-02T00:00:00Z", "2021-01-02T23:59:59Z"],
                   "comparison_date_range" => ["2021-01-01T00:00:00Z", "2021-01-01T23:59:59Z"]
                 },
                 "results" => %{
                   "all_visitors" => 1,
                   "steps" => [
                     %{"name" => "Visit /blog/announcement", "visitors" => 1},
                     %{"name" => "Signup", "visitors" => 1, "conversion_rate" => 100.0},
                     %{"name" => "Visit /cart/add/product", "visitors" => 0},
                     %{"name" => "Purchase", "visitors" => 0}
                   ]
                 },
                 "comparison_results" => %{
                   "all_visitors" => 2,
                   "steps" => [
                     %{
                       "name" => "Visit /blog/announcement",
                       "visitors" => 2,
                       "conversion_rate" => 100.0,
                       "conversion_rate_step" => 100.0,
                       "dropoff" => 0
                     },
                     %{
                       "name" => "Signup",
                       "visitors" => 1,
                       "conversion_rate" => 50.0,
                       "conversion_rate_step" => 50.0,
                       "dropoff" => 1
                     },
                     %{"name" => "Visit /cart/add/product", "visitors" => 0},
                     %{"name" => "Purchase", "visitors" => 0}
                   ]
                 }
               } = resp
      end

      test "compares against a custom period", %{conn: conn, site: site} do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with)
        populate_comparison_stats(site)

        resp =
          conn
          |> query_funnel(site, funnel.id, %{
            "date_range" => "day",
            "relative_date" => "2021-01-02",
            "include" => %{"compare" => ["2021-01-01", "2021-01-01"]}
          })
          |> json_response(200)

        assert %{
                 "query" => %{
                   "date_range" => ["2021-01-02T00:00:00Z", "2021-01-02T23:59:59Z"],
                   "comparison_date_range" => ["2021-01-01T00:00:00Z", "2021-01-01T23:59:59Z"]
                 },
                 "comparison_results" => %{
                   "all_visitors" => 2,
                   "steps" => [
                     %{"visitors" => 2},
                     %{"visitors" => 1},
                     %{"visitors" => 0},
                     %{"visitors" => 0}
                   ]
                 }
               } = resp
      end
    end

    describe "POST /api/stats/:domain/query/funnel - disallowed filters" do
      setup [:create_user, :log_in, :create_site]

      test "event:page", %{conn: conn, site: site} do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with)

        resp =
          conn
          |> query_funnel(site, funnel.id, %{
            "date_range" => "day",
            "filters" => [["is", "event:page", ["/pageA"]]]
          })
          |> json_response(400)

        assert resp == %{
                 "error" => "Funnels aren't available when the dashboard is filtered by pages",
                 "level" => "normal"
               }
      end

      test "event:goal", %{conn: conn, site: site} do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with)

        resp =
          conn
          |> query_funnel(site, funnel.id, %{
            "date_range" => "day",
            "filters" => [["is", "event:goal", ["Signup"]], ["is", "event:page", ["/pageA"]]]
          })
          |> json_response(400)

        assert resp == %{
                 "error" => "Funnels aren't available when the dashboard is filtered by goals",
                 "level" => "normal"
               }
      end

      test "period: realtime", %{conn: conn, site: site} do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with)

        resp =
          conn
          |> query_funnel(site, funnel.id, %{"date_range" => "realtime"})
          |> json_response(400)

        assert resp == %{
                 "error" =>
                   "Funnels aren't available when the dashboard is filtered by realtime period",
                 "level" => "normal"
               }
      end

      test "a nested goal filter", %{conn: conn, site: site} do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with)

        resp =
          conn
          |> query_funnel(site, funnel.id, %{
            "date_range" => "all",
            "filters" => [["has_not_done", ["is", "event:goal", ["Signup"]]]]
          })
          |> json_response(400)

        assert resp == %{
                 "error" => "Funnels aren't available when the dashboard is filtered by goals",
                 "level" => "normal"
               }
      end
    end

    describe "POST /api/stats/:domain/query/funnel - page scroll goals" do
      setup [:create_user, :log_in, :create_site]

      test "computes a funnel with page scroll goals", %{conn: conn, site: site} do
        goals = [
          insert(:goal, site: site, event_name: "Onboarding Start"),
          insert(:goal,
            site: site,
            page_path: "/onboard",
            scroll_threshold: 25,
            display_name: "Scroll 25% on /onboard"
          ),
          insert(:goal,
            site: site,
            page_path: "/onboard",
            scroll_threshold: 50,
            display_name: "Scroll 50% on /onboard"
          ),
          insert(:goal,
            site: site,
            page_path: "/onboard",
            scroll_threshold: 75,
            display_name: "Scroll 75% on /onboard"
          ),
          insert(:goal, site: site, page_path: "/onboard-completed")
        ]

        {:ok, funnel} =
          Plausible.Funnels.create(site, "Onboarding", Enum.map(goals, &%{"goal_id" => &1.id}))

        populate_stats(site, [
          # user 1 - completes the whole funnel
          build(:event, user_id: 1, name: "Onboarding Start", timestamp: ~N[2021-01-01 00:00:00]),
          build(:pageview, user_id: 1, pathname: "/onboard", timestamp: ~N[2021-01-01 00:00:10]),
          build(:engagement,
            user_id: 1,
            pathname: "/onboard",
            scroll_depth: 80,
            timestamp: ~N[2021-01-01 00:00:20]
          ),
          build(:pageview,
            user_id: 1,
            pathname: "/onboard-completed",
            timestamp: ~N[2021-01-01 00:00:30]
          ),
          # user 2 - drops off after scrolling 25% on /onboard
          build(:event, user_id: 2, name: "Onboarding Start", timestamp: ~N[2021-01-01 00:00:00]),
          build(:pageview, user_id: 2, pathname: "/onboard", timestamp: ~N[2021-01-01 00:00:10]),
          build(:engagement,
            user_id: 2,
            pathname: "/onboard",
            scroll_depth: 25,
            timestamp: ~N[2021-01-01 00:00:20]
          )
        ])

        resp =
          conn
          |> query_funnel(site, funnel.id, %{
            "date_range" => "day",
            "relative_date" => "2021-01-01"
          })
          |> json_response(200)

        assert %{
                 "query" => %{"funnel" => %{"name" => "Onboarding"}},
                 "results" => %{
                   "all_visitors" => 2,
                   "steps" => [
                     %{
                       "conversion_rate" => 100.0,
                       "conversion_rate_step" => 100.0,
                       "dropoff" => 0,
                       "name" => "Onboarding Start",
                       "visitors" => 2
                     },
                     %{
                       "conversion_rate" => 100.0,
                       "conversion_rate_step" => 100.0,
                       "dropoff" => 0,
                       "name" => "Scroll 25% on /onboard",
                       "visitors" => 2
                     },
                     %{
                       "conversion_rate" => 50.0,
                       "conversion_rate_step" => 50.0,
                       "dropoff" => 1,
                       "name" => "Scroll 50% on /onboard",
                       "visitors" => 1
                     },
                     %{
                       "conversion_rate" => 50.0,
                       "conversion_rate_step" => 100.0,
                       "dropoff" => 0,
                       "name" => "Scroll 75% on /onboard",
                       "visitors" => 1
                     },
                     %{
                       "conversion_rate" => 50.0,
                       "conversion_rate_step" => 100.0,
                       "dropoff" => 0,
                       "name" => "Visit /onboard-completed",
                       "visitors" => 1
                     }
                   ]
                 }
               } = resp
      end
    end

    describe "POST /api/stats/:domain/query/funnel - revenue" do
      setup [:create_user, :log_in, :create_site]

      test "reports revenue on the step whose goal is a revenue goal", %{
        conn: conn,
        site: site
      } do
        {:ok, funnel} = setup_checkout_funnel(site)

        populate_stats(site, [
          build(:pageview, pathname: "/checkout", user_id: @user_id),
          build(:pageview, pathname: "/checkout", user_id: @other_user_id),
          purchase(@user_id, "100"),
          purchase(@other_user_id, "300")
        ])

        assert [checkout_step, purchase_step] =
                 funnel_steps(conn, site, funnel, %{"date_range" => "day"})

        refute Map.has_key?(checkout_step, "revenue")
        refute Map.has_key?(checkout_step, "revenue_per_visitor")

        assert %{
                 "visitors" => 2,
                 "revenue" => %{
                   "short" => "$400.0",
                   "long" => "$400.00",
                   "value" => 400.0,
                   "currency" => "USD"
                 },
                 "revenue_per_visitor" => %{
                   "short" => "$200.0",
                   "long" => "$200.00",
                   "value" => 200.0,
                   "currency" => "USD"
                 }
               } = purchase_step
      end

      test "reports revenue for a dynamic funnel without goals", %{conn: conn, site: site} do
        {:ok, funnel} =
          Plausible.Funnels.create(
            site,
            "Test funnel",
            [%{"page_path" => "/checkout"}, %{"event_name" => "Purchase", "currency" => "USD"}]
          )

        funnel = Plausible.Repo.reload!(funnel)

        populate_stats(site, [
          build(:pageview, pathname: "/checkout", user_id: @user_id),
          build(:pageview, pathname: "/checkout", user_id: @other_user_id),
          purchase(@user_id, "100"),
          purchase(@other_user_id, "300")
        ])

        assert [checkout_step, purchase_step] =
                 funnel_steps(conn, site, funnel, %{"date_range" => "day"})

        refute Map.has_key?(checkout_step, "revenue")
        refute Map.has_key?(checkout_step, "revenue_per_visitor")

        assert %{
                 "visitors" => 2,
                 "revenue" => %{
                   "short" => "$400.0",
                   "long" => "$400.00",
                   "value" => 400.0,
                   "currency" => "USD"
                 },
                 "revenue_per_visitor" => %{
                   "short" => "$200.0",
                   "long" => "$200.00",
                   "value" => 200.0,
                   "currency" => "USD"
                 }
               } = purchase_step
      end

      test "divides the revenue by visitors, not by orders", %{conn: conn, site: site} do
        {:ok, funnel} = setup_checkout_funnel(site)

        populate_stats(site, [
          build(:pageview, pathname: "/checkout", user_id: @user_id),
          purchase(@user_id, "100"),
          purchase(@user_id, "300")
        ])

        assert [_checkout_step, purchase_step] =
                 funnel_steps(conn, site, funnel, %{"date_range" => "day"})

        assert %{
                 "visitors" => 1,
                 "revenue" => %{"long" => "$400.00"},
                 "revenue_per_visitor" => %{"long" => "$400.00"}
               } = purchase_step
      end

      test "counts the revenue of a mid-funnel step for everyone who reached it", %{
        conn: conn,
        site: site
      } do
        {:ok, [checkout, thanks]} =
          setup_goals(site, [{"page_path", "/checkout"}, {"page_path", "/thanks"}])

        purchase = insert(:goal, site: site, event_name: "Purchase", currency: "USD")
        {:ok, funnel} = funnel_with_goals(site, [checkout, purchase, thanks])

        populate_stats(site, [
          build(:pageview,
            pathname: "/checkout",
            user_id: @user_id,
            timestamp: ~N[2021-01-01 12:00:00]
          ),
          purchase(@user_id, "100", timestamp: ~N[2021-01-01 12:01:00]),
          build(:pageview,
            pathname: "/thanks",
            user_id: @user_id,
            timestamp: ~N[2021-01-01 12:02:00]
          ),
          build(:pageview,
            pathname: "/checkout",
            user_id: @other_user_id,
            timestamp: ~N[2021-01-01 13:00:00]
          ),
          purchase(@other_user_id, "300", timestamp: ~N[2021-01-01 13:01:00])
        ])

        assert [_checkout_step, purchase_step, thanks_step] =
                 funnel_steps(conn, site, funnel, %{
                   "date_range" => "day",
                   "relative_date" => "2021-01-01"
                 })

        assert %{
                 "visitors" => 2,
                 "revenue" => %{"long" => "$400.00"},
                 "revenue_per_visitor" => %{"long" => "$200.00"}
               } = purchase_step

        refute Map.has_key?(thanks_step, "revenue")
      end

      test "reports revenue for the comparison period", %{conn: conn, site: site} do
        {:ok, funnel} = setup_checkout_funnel(site)

        populate_stats(site, [
          build(:pageview,
            pathname: "/checkout",
            user_id: @user_id,
            timestamp: ~N[2021-01-02 12:00:00]
          ),
          purchase(@user_id, "100", timestamp: ~N[2021-01-02 12:01:00]),
          build(:pageview,
            pathname: "/checkout",
            user_id: @other_user_id,
            timestamp: ~N[2021-01-01 12:00:00]
          ),
          purchase(@other_user_id, "300", timestamp: ~N[2021-01-01 12:01:00])
        ])

        resp =
          conn
          |> query_funnel(site, funnel.id, %{
            "date_range" => "day",
            "relative_date" => "2021-01-02",
            "include" => %{"compare" => "previous_period"}
          })
          |> json_response(200)

        assert %{
                 "results" => %{
                   "steps" => [
                     _checkout_step,
                     %{"revenue" => %{"long" => "$100.00"}}
                   ]
                 },
                 "comparison_results" => %{
                   "steps" => [
                     _previous_checkout_step,
                     %{"revenue" => %{"long" => "$300.00"}}
                   ]
                 }
               } = resp
      end

      test "keeps every step in its own goal's currency", %{conn: conn, site: site} do
        donation = insert(:goal, site: site, event_name: "Donation", currency: "EUR")
        purchase = insert(:goal, site: site, event_name: "Purchase", currency: "USD")
        {:ok, funnel} = funnel_with_goals(site, [donation, purchase])

        populate_stats(site, [
          build(:event,
            name: "Donation",
            user_id: @user_id,
            revenue_reporting_amount: Decimal.new("10"),
            revenue_reporting_currency: "EUR",
            timestamp: ~N[2021-01-01 12:00:00]
          ),
          build(:event,
            name: "Donation",
            user_id: @other_user_id,
            revenue_reporting_amount: Decimal.new("20"),
            revenue_reporting_currency: "EUR",
            timestamp: ~N[2021-01-01 12:00:00]
          ),
          purchase(@user_id, "50", timestamp: ~N[2021-01-01 12:01:00])
        ])

        assert [donation_step, purchase_step] =
                 funnel_steps(conn, site, funnel, %{
                   "date_range" => "day",
                   "relative_date" => "2021-01-01"
                 })

        assert %{"revenue" => %{"long" => "€30.00", "currency" => "EUR"}} = donation_step
        assert %{"revenue" => %{"long" => "$50.00", "currency" => "USD"}} = purchase_step
      end

      test "reports no revenue for a funnel without a revenue goal", %{conn: conn, site: site} do
        {:ok, funnel} = setup_funnel(site, @build_funnel_with)

        populate_stats(site, [
          build(:pageview, pathname: "/blog/announcement", user_id: @user_id),
          build(:event, name: "Signup", user_id: @user_id)
        ])

        for step <- funnel_steps(conn, site, funnel, %{"date_range" => "day"}) do
          refute Map.has_key?(step, "revenue")
          refute Map.has_key?(step, "revenue_per_visitor")
        end
      end

      test "reports no revenue when the site has no access to revenue goals", %{
        conn: conn,
        site: site,
        user: user
      } do
        {:ok, funnel} = setup_checkout_funnel(site)

        site.team
        |> Plausible.Teams.Team.end_trial()
        |> Plausible.Repo.update!()

        subscribe_to_enterprise_plan(user, features: [Plausible.Billing.Feature.Funnels])

        populate_stats(site, [
          build(:pageview, pathname: "/checkout", user_id: @user_id),
          purchase(@user_id, "100")
        ])

        assert [_checkout_step, purchase_step] =
                 funnel_steps(conn, site, funnel, %{"date_range" => "day"})

        refute Map.has_key?(purchase_step, "revenue")
        refute Map.has_key?(purchase_step, "revenue_per_visitor")
      end

      test "reports zero revenue when the payment does not follow the order of a strict-order funnel",
           %{
             conn: conn,
             site: site
           } do
        {:ok, [checkout, signup]} =
          setup_goals(site, [{"page_path", "/checkout"}, {"event_name", "Signup"}])

        purchase = insert(:goal, site: site, event_name: "Purchase", currency: "USD")

        {:ok, funnel} =
          funnel_with_goals(site, [checkout, signup, purchase], funnel_type: :strict)

        populate_stats(site, [
          build(:pageview,
            pathname: "/checkout",
            user_id: @user_id,
            timestamp: ~N[2021-01-01 12:00:00]
          ),
          purchase(@user_id, "100", timestamp: ~N[2021-01-01 12:01:00]),
          build(:event,
            name: "Signup",
            user_id: @user_id,
            timestamp: ~N[2021-01-01 12:02:00]
          )
        ])

        assert [_checkout_step, _signup_step, purchase_step] =
                 funnel_steps(conn, site, funnel, %{
                   "date_range" => "day",
                   "relative_date" => "2021-01-01"
                 })

        assert %{
                 "visitors" => 0,
                 "revenue" => %{"long" => "$0.00"},
                 "revenue_per_visitor" => %{"long" => "$0.00"}
               } = purchase_step
      end

      test "reports revenue when the payment is in the last step of a flexible funnel",
           %{
             conn: conn,
             site: site
           } do
        {:ok, [checkout, signup]} =
          setup_goals(site, [{"page_path", "/checkout"}, {"event_name", "Signup"}])

        purchase = insert(:goal, site: site, event_name: "Purchase", currency: "USD")

        {:ok, funnel} =
          funnel_with_goals(site, [checkout, signup, purchase], funnel_type: :flexible)

        populate_stats(site, [
          build(:pageview,
            pathname: "/checkout",
            user_id: @user_id,
            timestamp: ~N[2021-01-01 12:00:00]
          ),
          purchase(@user_id, "100", timestamp: ~N[2021-01-01 12:01:00])
        ])

        assert [_checkout_step, _signup_step, purchase_step] =
                 funnel_steps(conn, site, funnel, %{
                   "date_range" => "day",
                   "relative_date" => "2021-01-01"
                 })

        assert %{
                 "visitors" => 1,
                 "revenue" => %{"long" => "$100.00"},
                 "revenue_per_visitor" => %{"long" => "$100.00"}
               } = purchase_step
      end
    end

    defp setup_checkout_funnel(site) do
      {:ok, [checkout]} = setup_goals(site, [{"page_path", "/checkout"}])
      purchase = insert(:goal, site: site, event_name: "Purchase", currency: "USD")

      funnel_with_goals(site, [checkout, purchase])
    end

    defp funnel_with_goals(site, goals, opts \\ []) do
      Plausible.Funnels.create(
        site,
        "Test funnel",
        Enum.map(goals, &%{"goal_id" => &1.id}),
        opts
      )
    end

    defp purchase(user_id, amount, attrs \\ []) do
      build(
        :event,
        Keyword.merge(
          [
            name: "Purchase",
            user_id: user_id,
            revenue_reporting_amount: Decimal.new(amount),
            revenue_reporting_currency: "USD"
          ],
          attrs
        )
      )
    end

    defp query_funnel(conn, site, funnel_id, params) do
      params = Map.merge(%{"funnel_id" => funnel_id, "filters" => []}, params)

      post(conn, "/api/stats/#{site.domain}/query/funnel", params)
    end

    defp funnel_steps(conn, site, funnel, params) do
      conn
      |> query_funnel(site, funnel.id, params)
      |> json_response(200)
      |> get_in(["results", "steps"])
    end

    defp setup_goals(site, goals) when is_list(goals) do
      goals =
        Enum.map(goals, fn {type, value} ->
          {:ok, g} = Plausible.Goals.create(site, %{type => value})
          g
        end)

      {:ok, goals}
    end

    defp setup_funnel(site, goal_names, opts \\ []) do
      {:ok, goals} = setup_goals(site, goal_names)

      funnel_with_goals(site, goals, opts)
    end
  end
end
