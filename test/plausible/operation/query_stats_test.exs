defmodule Plausible.Operation.QueryStatsTest do
  use Plausible.DataCase, async: true

  alias Plausible.Operation
  alias Plausible.Operation.{Context, InputSchemaError, QueryStats}
  alias Plausible.Stats.QueryError

  setup [:create_user, :create_site]

  setup %{user: user, site: site} do
    {:ok, context: %Context{user: user, site: site}}
  end

  describe "authorization" do
    setup %{site: site} do
      {:ok, params: %{"site_id" => site.domain, "metrics" => ["visitors"], "date_range" => "all"}}
    end

    test "permits a member of the site's team", %{context: context, params: params} do
      assert {:ok, _result} = Operation.run(QueryStats, context, params)
    end

    test "permits a guest of the site", %{site: site, params: params} do
      guest = add_guest(site, role: :viewer)

      assert {:ok, _result} =
               Operation.run(QueryStats, %Context{user: guest, site: site}, params)
    end

    test "refuses a user without access to the site", %{site: site, params: params} do
      context = %Context{user: new_user(), site: site}

      assert {:error, :site_not_found} = Operation.run(QueryStats, context, params)
    end

    test "refuses a site outside the team that the context is limited to", %{
      context: context,
      params: params
    } do
      context = %{context | team: new_site().team}

      assert {:error, :site_not_found} = Operation.run(QueryStats, context, params)
    end

    test "refuses a context without a site", %{user: user, params: params} do
      assert {:error, :site_not_found} =
               Operation.run(QueryStats, %Context{user: user}, params)
    end

    test "refuses a locked team", %{context: context, site: site, params: params} do
      site
      |> Repo.preload(:team)
      |> Map.fetch!(:team)
      |> Ecto.Changeset.change(locked: true)
      |> Repo.update!()

      assert {:error, :site_locked} =
               Operation.run(QueryStats, %{context | site: Repo.reload!(site)}, params)
    end

    test "authorizes before it validates the input", %{site: site} do
      context = %Context{user: new_user(), site: site}

      assert {:error, :site_not_found} = Operation.run(QueryStats, context, %{})
    end
  end

  test "returns the query error when the input matches the schema but the query is invalid", %{
    site: site,
    context: context
  } do
    params = %{
      "site_id" => site.domain,
      "metrics" => ["conversion_rate"],
      "date_range" => "all"
    }

    assert {:error, %QueryError{code: code}} = Operation.run(QueryStats, context, params)
    refute code == :failed_schema_validation
  end

  test "required properties are missing", %{context: context} do
    assert {:error,
            %InputSchemaError{
              code: :failed_schema_validation,
              message: "#: Required properties site_id, metrics, date_range were not present."
            }} = Operation.run(QueryStats, context, %{})
  end

  describe "input schema: metrics" do
    test "public API does not recognize exit_rate metric", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["exit_rate"],
        "date_range" => "all"
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error =~ "Invalid metric"
    end

    test "public API does not recognize total_visitors metric", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["total_visitors"],
        "date_range" => "all"
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error =~ "Invalid metric"
    end

    test "same metric queried multiple times", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["events", "visitors", "visitors"],
        "date_range" => "all"
      }

      assert {:error,
              %InputSchemaError{
                code: :failed_schema_validation,
                message: "#/metrics: Expected items to be unique but they were not."
              }} =
               Operation.run(QueryStats, context, params)
    end

    test "no metrics passed", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => [],
        "date_range" => "all"
      }

      assert {:error,
              %InputSchemaError{
                code: :failed_schema_validation,
                message: "#/metrics: Expected a minimum of 1 items but got 0."
              }} =
               Operation.run(QueryStats, context, params)
    end
  end

  describe "input schema: filters validation" do
    for operation <- [
          :is,
          :is_not,
          :matches,
          :matches_not,
          :contains,
          :contains_not
        ] do
      test "#{operation} filter with invalid clause", %{site: site, context: context} do
        params = %{
          "site_id" => site.domain,
          "metrics" => ["visitors"],
          "date_range" => "all",
          "filters" => [
            [Atom.to_string(unquote(operation)), "event:name", "foo"]
          ]
        }

        assert {:error, %InputSchemaError{message: error}} =
                 Operation.run(QueryStats, context, params)

        assert error ==
                 "#/filters/0: Invalid filter [\"#{unquote(operation)}\", \"event:name\", \"foo\"]"
      end
    end

    for operation <- [:matches_wildcard, :matches_wildcard_not] do
      test "#{operation} is not a valid filter operation in public API", %{
        site: site,
        context: context
      } do
        params = %{
          "site_id" => site.domain,
          "metrics" => ["visitors"],
          "date_range" => "all",
          "filters" => [
            [Atom.to_string(unquote(operation)), "event:name", ["foo"]]
          ]
        }

        assert {:error, %InputSchemaError{message: error}} =
                 Operation.run(QueryStats, context, params)

        assert error ==
                 "#/filters/0: Invalid filter [\"#{unquote(operation)}\", \"event:name\", [\"foo\"]]"
      end
    end

    for too_short_filter <- [
          [],
          ["and"],
          ["or"],
          ["and", []],
          ["or", []],
          ["not"],
          ["is_not"],
          ["is_not", "event:name"],
          ["has_done"],
          ["has_not_done"]
        ] do
      test "errors on too short filter #{inspect(too_short_filter)}", %{
        site: site,
        context: context
      } do
        params = %{
          "site_id" => site.domain,
          "metrics" => ["visitors"],
          "date_range" => "all",
          "filters" => [
            unquote(too_short_filter)
          ]
        }

        assert {:error, %InputSchemaError{message: error}} =
                 Operation.run(QueryStats, context, params)

        assert error == ~s(#/filters/0: Invalid filter #{inspect(unquote(too_short_filter))})
      end
    end

    valid_filter = ["is", "event:props:foobar", ["value"]]

    for too_long_filter <- [
          ["and", [valid_filter], "extra"],
          ["or", [valid_filter], []],
          ["not", valid_filter, 1],
          Enum.concat(valid_filter, [true])
        ] do
      test "errors on too long filter #{inspect(too_long_filter)}", %{
        site: site,
        context: context
      } do
        params = %{
          "site_id" => site.domain,
          "metrics" => ["visitors"],
          "date_range" => "all",
          "filters" => [
            unquote(too_long_filter)
          ]
        }

        assert {:error, %InputSchemaError{message: error}} =
                 Operation.run(QueryStats, context, params)

        assert error == ~s(#/filters/0: Invalid filter #{inspect(unquote(too_long_filter))})
      end
    end

    test "filtering by invalid operation", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "filters" => [
          ["exists?", "event:name", ["foo"]]
        ]
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/filters/0: Invalid filter [\"exists?\", \"event:name\", [\"foo\"]]"
    end

    test "invalid event filter", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "filters" => [
          ["is", "event:device", ["foo"]]
        ]
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/filters/0: Invalid filter [\"is\", \"event:device\", [\"foo\"]]"
    end

    test "invalid visit filter", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "filters" => [
          ["is", "visit:name", ["foo"]]
        ]
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/filters/0: Invalid filter [\"is\", \"visit:name\", [\"foo\"]]"
    end

    test "invalid filter", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "filters" => "foobar"
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/filters: Type mismatch. Expected Array but got String."
    end

    for operator <- ["not", "or", "has_done", "has_not_done"] do
      test "invalid `#{operator}` clause", %{site: site, context: context} do
        params = %{
          "site_id" => site.domain,
          "metrics" => ["visitors"],
          "date_range" => "all",
          "filters" => [[unquote(operator), []]]
        }

        assert {:error, %InputSchemaError{message: error}} =
                 Operation.run(QueryStats, context, params)

        assert error == "#/filters/0: Invalid filter [\"#{unquote(operator)}\", []]"
      end
    end

    for operation <- [:matches, :matches_not] do
      test "case_sensitive modifier is not valid for #{operation}", %{
        site: site,
        context: context
      } do
        params = %{
          "site_id" => site.domain,
          "metrics" => ["visitors"],
          "date_range" => "all",
          "filters" => [
            [
              Atom.to_string(unquote(operation)),
              "event:hostname",
              ["a.plausible.io"],
              %{"case_sensitive" => false}
            ]
          ]
        }

        assert {:error, %InputSchemaError{message: error}} =
                 Operation.run(QueryStats, context, params)

        assert error ==
                 "#/filters/0: Invalid filter [\"#{unquote(operation)}\", \"event:hostname\", [\"a.plausible.io\"], %{\"case_sensitive\" => false}]"
      end
    end
  end

  describe "input schema: include validation" do
    test "setting invalid imports value", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "include" => "foobar"
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/include: Type mismatch. Expected Object but got String."
    end
  end

  describe "input schema: pagination validation" do
    test "out of range limit value", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "pagination" => %{"limit" => 100_000}
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/pagination/limit: Expected the value to be <= 10000"
    end

    test "out of range offset value", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "pagination" => %{"offset" => -5}
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/pagination/offset: Expected the value to be >= 0"
    end
  end

  describe "input schema: event:goal filter validation" do
    test "unsupported filter", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "filters" => [
          ["is_not", "event:goal", ["Signup"]]
        ]
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/filters/0: Invalid filter [\"is_not\", \"event:goal\", [\"Signup\"]]"
    end
  end

  describe "input schema: date range validation" do
    for shortcut <- ["realtime", "30m"] do
      test "public API does not recognize #{shortcut} date_range", %{site: site, context: context} do
        params = %{
          "site_id" => site.domain,
          "metrics" => ["visitors"],
          "date_range" => unquote(shortcut)
        }

        assert {:error, %InputSchemaError{message: error}} =
                 Operation.run(QueryStats, context, params)

        assert error =~ "Invalid date range"
      end
    end

    for invalid_value <- ["-1d", "foo", ["21415-00", "eee"]] do
      test "errors on invalid date range value (#{inspect(invalid_value)})", %{
        site: site,
        context: context
      } do
        params = %{
          "site_id" => site.domain,
          "date_range" => unquote(invalid_value),
          "metrics" => ["visitors"]
        }

        assert {:error, %InputSchemaError{message: error}} =
                 Operation.run(QueryStats, context, params)

        assert error == "#/date_range: Invalid date range #{inspect(unquote(invalid_value))}"
      end
    end

    test "custom date range is invalid when timestamp timezone is invalid", %{
      site: site,
      context: context
    } do
      params = %{
        "site_id" => site.domain,
        "date_range" => ["2021-02-03T00:00:00-25:00", "2021-02-03T23:59:59-25:00"],
        "metrics" => ["visitors"]
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error ==
               "#/date_range: Invalid date range [\"2021-02-03T00:00:00-25:00\", \"2021-02-03T23:59:59-25:00\"]"
    end

    test "custom date range is invalid when date and timestamp are combined", %{
      site: site,
      context: context
    } do
      params = %{
        "site_id" => site.domain,
        "date_range" => ["2021-02-03T00:00:00Z", "2021-02-04"],
        "metrics" => ["visitors"]
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error ==
               "#/date_range: Invalid date range [\"2021-02-03T00:00:00Z\", \"2021-02-04\"]"
    end
  end

  describe "input schema: dimensions validation" do
    test "time:minute dimension fails public schema validation", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "dimensions" => ["time:minute"]
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/dimensions/0: Invalid dimension \"time:minute\""
    end

    test "invalid custom property dimension", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "dimensions" => ["event:props:"]
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/dimensions/0: Invalid dimension \"event:props:\""
    end

    test "invalid dimension name passed", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "dimensions" => ["visitors"]
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/dimensions/0: Invalid dimension \"visitors\""
    end

    test "invalid dimension", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "dimensions" => "foobar"
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/dimensions: Type mismatch. Expected Array but got String."
    end

    test "dimensions are not unique", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "dimensions" => ["event:name", "event:name"]
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/dimensions: Expected items to be unique but they were not."
    end
  end

  describe "input schema: order_by validation" do
    test "ordering by invalid value", %{site: site, context: context} do
      params = %{
        "site_id" => site.domain,
        "metrics" => ["visitors"],
        "date_range" => "all",
        "order_by" => [["visssss", "desc"]]
      }

      assert {:error, %InputSchemaError{message: error}} =
               Operation.run(QueryStats, context, params)

      assert error == "#/order_by/0/0: Invalid value in order_by \"visssss\""
    end
  end

  @tag :ce_build_only
  test "revenue metrics are not available on CE", %{site: site, context: context} do
    params = %{
      "site_id" => site.domain,
      "metrics" => ["total_revenue", "average_revenue"],
      "date_range" => "all"
    }

    assert {:error, %InputSchemaError{message: error}} =
             Operation.run(QueryStats, context, params)

    assert error ==
             "#/metrics/0: Invalid metric \"total_revenue\"\n#/metrics/1: Invalid metric \"average_revenue\""
  end
end
