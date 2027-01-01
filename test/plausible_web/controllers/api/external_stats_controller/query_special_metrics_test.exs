defmodule PlausibleWeb.Api.ExternalStatsController.QuerySpecialMetricsTest do
  use PlausibleWeb.ConnCase

  setup [:create_user, :create_site, :create_api_key, :use_api_key]

  test "returns conversion_rate in a goal filtered custom prop breakdown", %{
    conn: conn,
    site: site
  } do
    populate_stats(site, [
      build(:pageview, pathname: "/blog/1", "meta.key": ["author"], "meta.value": ["Uku"]),
      build(:pageview, pathname: "/blog/2", "meta.key": ["author"], "meta.value": ["Uku"]),
      build(:pageview, pathname: "/blog/3", "meta.key": ["author"], "meta.value": ["Uku"]),
      build(:pageview, pathname: "/blog/1", "meta.key": ["author"], "meta.value": ["Marko"]),
      build(:pageview,
        pathname: "/blog/2",
        "meta.key": ["author"],
        "meta.value": ["Marko"],
        user_id: 1
      ),
      build(:pageview,
        pathname: "/blog/3",
        "meta.key": ["author"],
        "meta.value": ["Marko"],
        user_id: 1
      ),
      build(:pageview, pathname: "/blog"),
      build(:pageview, "meta.key": ["author"], "meta.value": ["Marko"]),
      build(:pageview)
    ])

    insert(:goal, %{site: site, page_path: "/blog**"})

    conn =
      post(conn, "/api/v2/query", %{
        "site_id" => site.domain,
        "date_range" => "all",
        "filters" => [["is", "event:goal", ["Visit /blog**"]]],
        "metrics" => ["visitors", "events", "conversion_rate"],
        "dimensions" => ["event:props:author"]
      })

    assert json_response(conn, 200)["results"] == [
             %{"dimensions" => ["Uku"], "metrics" => [3, 3, 37.5]},
             %{"dimensions" => ["Marko"], "metrics" => [2, 3, 25.0]},
             %{"dimensions" => ["(none)"], "metrics" => [1, 1, 12.5]}
           ]
  end

  test "returns conversion_rate alone in a goal filtered custom prop breakdown", %{
    conn: conn,
    site: site
  } do
    populate_stats(site, [
      build(:pageview, pathname: "/blog/1", "meta.key": ["author"], "meta.value": ["Uku"]),
      build(:pageview)
    ])

    insert(:goal, %{site: site, page_path: "/blog**"})

    conn =
      post(conn, "/api/v2/query", %{
        "site_id" => site.domain,
        "metrics" => ["conversion_rate"],
        "date_range" => "all",
        "dimensions" => ["event:props:author"],
        "filters" => [["is", "event:goal", ["Visit /blog**"]]]
      })

    %{"results" => results} = json_response(conn, 200)

    assert results == [
             %{"dimensions" => ["Uku"], "metrics" => [50]}
           ]
  end

  test "returns conversion_rate in a goal filtered event:page breakdown", %{
    conn: conn,
    site: site
  } do
    populate_stats(site, [
      build(:event, pathname: "/en/register", name: "pageview"),
      build(:event, pathname: "/en/register", name: "Signup"),
      build(:event, pathname: "/en/register", name: "Signup"),
      build(:event, pathname: "/it/register", name: "Signup", user_id: 1),
      build(:event, pathname: "/it/register", name: "Signup", user_id: 1),
      build(:event, pathname: "/it/register", name: "pageview")
    ])

    insert(:goal, %{site: site, event_name: "Signup"})

    conn =
      post(conn, "/api/v2/query", %{
        "site_id" => site.domain,
        "date_range" => "all",
        "dimensions" => ["event:page"],
        "filters" => [["is", "event:goal", ["Signup"]]],
        "metrics" => ["visitors", "events", "group_conversion_rate"]
      })

    assert json_response(conn, 200)["results"] == [
             %{"dimensions" => ["/en/register"], "metrics" => [2, 2, 66.67]},
             %{"dimensions" => ["/it/register"], "metrics" => [1, 2, 50.0]}
           ]
  end

  test "returns conversion_rate alone in a goal filtered event:page breakdown", %{
    conn: conn,
    site: site
  } do
    populate_stats(site, [
      build(:event, pathname: "/en/register", name: "pageview"),
      build(:event, pathname: "/en/register", name: "Signup")
    ])

    insert(:goal, %{site: site, event_name: "Signup"})

    conn =
      post(conn, "/api/v2/query", %{
        "site_id" => site.domain,
        "date_range" => "all",
        "filters" => [["is", "event:goal", ["Signup"]]],
        "metrics" => ["group_conversion_rate"],
        "dimensions" => ["event:page"]
      })

    assert json_response(conn, 200)["results"] == [
             %{"dimensions" => ["/en/register"], "metrics" => [50.0]}
           ]
  end

  test "returns conversion_rate in a multi-goal filtered visit:screen_size breakdown", %{
    conn: conn,
    site: site
  } do
    populate_stats(site, [
      build(:event, screen_size: "Mobile", name: "pageview"),
      build(:event, screen_size: "Mobile", name: "AddToCart"),
      build(:event, screen_size: "Mobile", name: "AddToCart"),
      build(:event, screen_size: "Desktop", name: "AddToCart", user_id: 1),
      build(:event, screen_size: "Desktop", name: "Purchase", user_id: 1),
      build(:event, screen_size: "Desktop", name: "pageview")
    ])

    # Make sure that revenue goals are treated the same
    # way as regular custom event goals
    insert(:goal, %{site: site, event_name: "Purchase", currency: :EUR})
    insert(:goal, %{site: site, event_name: "AddToCart"})

    conn =
      post(conn, "/api/v2/query", %{
        "site_id" => site.domain,
        "metrics" => ["visitors", "events", "group_conversion_rate"],
        "date_range" => "all",
        "dimensions" => ["visit:device"],
        "filters" => [["is", "event:goal", ["AddToCart", "Purchase"]]]
      })

    %{"results" => results} = json_response(conn, 200)

    assert results == [
             %{"dimensions" => ["Mobile"], "metrics" => [2, 2, 66.67]},
             %{"dimensions" => ["Desktop"], "metrics" => [1, 2, 50]}
           ]
  end

  test "returns conversion_rate alone in a goal filtered visit:screen_size breakdown", %{
    conn: conn,
    site: site
  } do
    populate_stats(site, [
      build(:event, screen_size: "Mobile", name: "pageview"),
      build(:event, screen_size: "Mobile", name: "AddToCart")
    ])

    insert(:goal, %{site: site, event_name: "AddToCart"})

    conn =
      post(conn, "/api/v2/query", %{
        "site_id" => site.domain,
        "metrics" => ["conversion_rate"],
        "date_range" => "all",
        "dimensions" => ["visit:device"],
        "filters" => [["is", "event:goal", ["AddToCart"]]]
      })

    %{"results" => results} = json_response(conn, 200)

    assert results == [
             %{"dimensions" => ["Mobile"], "metrics" => [50]}
           ]
  end

  test "returns group_conversion_rate with event:goal as a dimension", %{
    conn: conn,
    site: site
  } do
    populate_stats(site, [
      build(:event, pathname: "/en/register", name: "pageview"),
      build(:event, pathname: "/en/register", name: "Signup"),
      build(:event, pathname: "/en/register", name: "Signup"),
      build(:event, pathname: "/it/register", name: "Signup", user_id: 1),
      build(:event, pathname: "/it/register", name: "Signup", user_id: 1),
      build(:event, pathname: "/it/register", name: "pageview")
    ])

    insert(:goal, %{site: site, event_name: "Signup"})

    conn =
      post(conn, "/api/v2/query", %{
        "site_id" => site.domain,
        "date_range" => "all",
        "dimensions" => ["event:goal", "event:page"],
        "metrics" => ["visitors", "group_conversion_rate"]
      })

    assert json_response(conn, 200)["results"] == [
             %{"dimensions" => ["Signup", "/en/register"], "metrics" => [2, 66.67]},
             %{"dimensions" => ["Signup", "/it/register"], "metrics" => [1, 50.0]}
           ]
  end

  test "returns group_conversion_rate with only event:goal as a dimension", %{
    conn: conn,
    site: site
  } do
    populate_stats(site, [
      build(:pageview, user_id: 101),
      build(:event, name: "Signup", user_id: 102),
      build(:event, name: "Signup", user_id: 103),
      build(:pageview, user_id: 104)
    ])

    insert(:goal, %{site: site, event_name: "Signup"})

    conn =
      post(conn, "/api/v2/query", %{
        "site_id" => site.domain,
        "date_range" => "all",
        "dimensions" => ["event:goal"],
        "metrics" => ["visitors", "group_conversion_rate"]
      })

    # 2 of the 4 visitors converted
    assert json_response(conn, 200)["results"] == [
             %{"dimensions" => ["Signup"], "metrics" => [2, 50.0]}
           ]
  end

  test "returns group_conversion_rate by event:goal and visit:source in either order", %{
    conn: conn,
    site: site,
    api_key: api_key
  } do
    populate_stats(site, [
      build(:pageview, referrer_source: "Google", user_id: 201),
      build(:pageview, referrer_source: "Google", user_id: 202),
      build(:event, name: "Signup", referrer_source: "Google", user_id: 203),
      build(:event, name: "Signup", referrer_source: "Google", user_id: 204),
      build(:pageview, referrer_source: "Twitter", user_id: 205),
      build(:pageview, referrer_source: "Twitter", user_id: 206),
      build(:pageview, referrer_source: "Twitter", user_id: 207),
      build(:event, name: "Signup", referrer_source: "Twitter", user_id: 208)
    ])

    insert(:goal, %{site: site, event_name: "Signup"})

    query = fn conn, dimensions ->
      conn
      |> post("/api/v2/query", %{
        "site_id" => site.domain,
        "date_range" => "all",
        "dimensions" => dimensions,
        "metrics" => ["visitors", "group_conversion_rate"]
      })
      |> json_response(200)
    end

    # Each rate is out of all visitors from that source: 2/4 for Google,
    # 1/4 for Twitter, whichever order the dimensions are given in.
    goal_first = query.(conn, ["event:goal", "visit:source"])

    assert goal_first["results"] == [
             %{"dimensions" => ["Signup", "Google"], "metrics" => [2, 50.0]},
             %{"dimensions" => ["Signup", "Twitter"], "metrics" => [1, 25.0]}
           ]

    source_first_conn =
      conn
      |> recycle()
      |> put_req_header("authorization", "Bearer #{api_key}")

    source_first = query.(source_first_conn, ["visit:source", "event:goal"])

    assert source_first["results"] == [
             %{"dimensions" => ["Google", "Signup"], "metrics" => [2, 50.0]},
             %{"dimensions" => ["Twitter", "Signup"], "metrics" => [1, 25.0]}
           ]
  end

  test "returns group_conversion_rate for multiple goals completed by the same visitor", %{
    conn: conn,
    site: site
  } do
    populate_stats(site, [
      build(:event, name: "Signup", user_id: 301),
      build(:event, name: "Purchase", user_id: 301),
      build(:event, name: "Signup", user_id: 302),
      build(:pageview, user_id: 303),
      build(:pageview, user_id: 304)
    ])

    insert(:goal, %{site: site, event_name: "Signup"})
    insert(:goal, %{site: site, event_name: "Purchase"})

    conn =
      post(conn, "/api/v2/query", %{
        "site_id" => site.domain,
        "date_range" => "all",
        "dimensions" => ["event:goal"],
        "metrics" => ["visitors", "group_conversion_rate"]
      })

    # Visitor 301 counts towards both goals, but only once in the
    # 4-visitor total each rate is divided by.
    assert json_response(conn, 200)["results"] == [
             %{"dimensions" => ["Signup"], "metrics" => [2, 50.0]},
             %{"dimensions" => ["Purchase"], "metrics" => [1, 25.0]}
           ]
  end

  test "can break down by visit:device with only percentage metric", %{conn: conn, site: site} do
    site_import = insert(:site_import, site: site)

    populate_stats(site, site_import.id, [
      build(:pageview, screen_size: "Mobile"),
      build(:pageview, screen_size: "Mobile"),
      build(:pageview, screen_size: "Desktop"),
      build(:imported_visitors, visitors: 5, date: ~D[2021-01-01]),
      build(:imported_devices, device: "Desktop", visitors: 5, date: ~D[2021-01-01])
    ])

    conn =
      post(conn, "/api/v2/query", %{
        "site_id" => site.domain,
        "metrics" => ["percentage"],
        "date_range" => "all",
        "dimensions" => ["visit:device"],
        "include" => %{"imports" => true}
      })

    assert json_response(conn, 200)["results"] == [
             %{"dimensions" => ["Desktop"], "metrics" => [75.0]},
             %{"dimensions" => ["Mobile"], "metrics" => [25.0]}
           ]
  end
end
