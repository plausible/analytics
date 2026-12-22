defmodule PlausibleWeb.MCP.MCPControllerTest do
  use PlausibleWeb.ConnCase
  use Plausible.Test.Support.DNS

  alias Plausible.Auth.Scopes
  alias Plausible.OAuth
  alias Plausible.OAuth.{ProtectedResources, Token}
  alias Plausible.Operation.{ListSites, QueryStats}
  alias Plausible.Stats.JSONSchema

  @version "2026-07-28"

  @valid_client_meta %{
    "io.modelcontextprotocol/protocolVersion" => @version,
    "io.modelcontextprotocol/clientCapabilities" => %{}
  }

  @tools_list_request %{
    "jsonrpc" => "2.0",
    "id" => 1,
    "method" => "tools/list",
    "params" => %{"_meta" => @valid_client_meta}
  }

  @first_page_meta %{"after" => nil, "before" => nil, "limit" => 100}

  @list_sites_request %{
    "jsonrpc" => "2.0",
    "id" => 1,
    "method" => "tools/call",
    "params" => %{"name" => "list_sites", "arguments" => %{}, "_meta" => @valid_client_meta}
  }

  @expected_meta %{
    "io.modelcontextprotocol/serverInfo" => %{
      "name" => Plausible.product_name(),
      "version" => to_string(Application.spec(:plausible, :vsn))
    }
  }

  setup [:create_user, :create_team]

  describe "recording when the grant was last used" do
    test "does not set last_used_at on a revoked token", %{user: user, team: team} do
      token = Token.generate(:access).raw

      grant =
        insert(:oauth_grant,
          user: user,
          team: team,
          access_token: token,
          revoked_at: NaiveDateTime.utc_now(:second)
        )

      assert_invalid_token(list_tools(token))
      assert %{last_used_at: nil} = Plausible.Repo.reload!(grant)
    end

    test "does not set last_used_at once the user can no longer act in the team", %{
      user: user,
      team: team
    } do
      token = Token.generate(:access).raw
      grant = insert(:oauth_grant, user: user, team: team, access_token: token)

      Plausible.Repo.get_by!(Plausible.Teams.Membership, user_id: user.id, team_id: team.id)
      |> Ecto.Changeset.change(role: :guest)
      |> Plausible.Repo.update!()

      assert_invalid_token(list_tools(token))
      assert %{last_used_at: nil} = Plausible.Repo.reload!(grant)
    end

    test "sets last_used_at on a grant that's never been used before", %{user: user, team: team} do
      token = Token.generate(:access).raw
      grant = insert(:oauth_grant, user: user, team: team, access_token: token)

      assert list_tools(token).status == 200
      assert %{last_used_at: %NaiveDateTime{}} = Plausible.Repo.reload!(grant)
    end

    test "does not overwrite last_used_at if it's within the last 5 minutes", %{
      user: user,
      team: team
    } do
      token = Token.generate(:access).raw
      one_minute_ago = :second |> NaiveDateTime.utc_now() |> NaiveDateTime.add(-1, :minute)

      grant =
        insert(:oauth_grant,
          user: user,
          team: team,
          access_token: token,
          last_used_at: one_minute_ago
        )

      assert list_tools(token).status == 200
      assert_matches %{last_used_at: ^one_minute_ago} = Plausible.Repo.reload!(grant)
    end

    test "overwrites last_used_at if it's older than 5 minutes", %{user: user, team: team} do
      token = Token.generate(:access).raw
      ten_minutes_ago = :second |> NaiveDateTime.utc_now() |> NaiveDateTime.add(-10, :minute)

      grant =
        insert(:oauth_grant,
          user: user,
          team: team,
          access_token: token,
          last_used_at: ten_minutes_ago
        )

      assert list_tools(token).status == 200
      assert %{last_used_at: last_used_at} = Plausible.Repo.reload!(grant)
      assert NaiveDateTime.after?(last_used_at, ten_minutes_ago)
    end
  end

  describe "authentication" do
    test "401s once the user is demoted to a role that cannot hold a grant, without revoking it",
         %{user: user, team: team} do
      token = Token.generate(:access).raw
      insert(:oauth_grant, user: user, team: team, access_token: token)

      Plausible.Repo.get_by!(Plausible.Teams.Membership, user_id: user.id, team_id: team.id)
      |> Ecto.Changeset.change(role: :guest)
      |> Plausible.Repo.update!()

      assert_invalid_token(list_tools(token))
      assert {:ok, %{revoked_at: nil}} = OAuth.find_access_token(token, ProtectedResources.mcp())
    end

    test "401s once the user is no longer a member of the team, without revoking it", %{
      user: user,
      team: team
    } do
      token = Token.generate(:access).raw
      insert(:oauth_grant, user: user, team: team, access_token: token)

      remove_from_team(user, team)

      assert_invalid_token(list_tools(token))
      assert {:ok, %{revoked_at: nil}} = OAuth.find_access_token(token, ProtectedResources.mcp())
    end

    test "acts with the role the user currently holds", %{user: user, team: team} do
      token = Token.generate(:access).raw
      insert(:oauth_grant, user: user, team: team, access_token: token)

      Plausible.Repo.get_by!(Plausible.Teams.Membership, user_id: user.id, team_id: team.id)
      |> Ecto.Changeset.change(role: :viewer)
      |> Plausible.Repo.update!()

      assert %{"result" => %{"isError" => false}} = call_list_sites(token)
    end

    test "401s without a token, pointing at metadata that actually resolves", %{conn: conn} do
      conn =
        conn
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/list")
        |> post("/mcp", @tools_list_request)

      assert json_response(conn, 401) == %{"error" => "unauthorized"}

      assert [challenge] = get_resp_header(conn, "www-authenticate")
      assert [_, metadata_url] = Regex.run(~r/resource_metadata="([^"]+)"/, challenge)

      metadata = build_conn() |> get(URI.parse(metadata_url).path) |> json_response(200)

      assert metadata == %{
               "resource" => ProtectedResources.get_resource_url(ProtectedResources.mcp()),
               "authorization_servers" => [Plausible.OAuth.issuer()],
               "scopes_supported" => ProtectedResources.mcp().scopes_supported,
               "bearer_methods_supported" => ["header"]
             }
    end

    test "tools/call requires a token too", %{conn: conn} do
      conn =
        conn
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "list_sites")
        |> post("/mcp", @list_sites_request)

      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "a notification requires a token", %{conn: conn} do
      conn = post(conn, "/mcp", %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

      assert json_response(conn, 401) == %{"error" => "unauthorized"}
    end

    test "401s an unknown token", %{conn: conn} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer not-a-token")
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/list")
        |> post("/mcp", @tools_list_request)

      assert json_response(conn, 401) == %{"error" => "invalid_token"}
    end

    # A token that is ours, unexpired and unrevoked must still be refused if it
    # was issued for a different resource. This is what pins the controller to
    # `ProtectedResources.mcp()`.
    test "401s a token issued for another resource", %{conn: conn, user: user, team: team} do
      token = Token.generate(:access).raw

      insert(:oauth_grant,
        user: user,
        team: team,
        access_token: token,
        resource: "https://elsewhere.example/mcp"
      )

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/list")
        |> post("/mcp", @tools_list_request)

      assert json_response(conn, 401) == %{"error" => "invalid_token"}
    end

    test "a malformed request on a method needing no token is 400, not a crash", %{conn: conn} do
      conn =
        conn
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "server/discover")
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "server/discover",
          "params" => "not-an-object"
        })

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{
                 "code" => -32_602,
                 "message" =>
                   "Missing or invalid _meta field: io.modelcontextprotocol/protocolVersion"
               }
             }
    end
  end

  describe "envelope validation" do
    setup :insert_token

    test "rejects a protocol version header disagreeing with the body", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> put_req_header("mcp-method", "tools/list")
        |> post("/mcp", @tools_list_request)

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{
                 "code" => -32_020,
                 "message" => "Header mcp-protocol-version does not match _meta protocolVersion"
               }
             }
    end

    test "rejects a method header disagreeing with the body", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "server/discover")
        |> post("/mcp", @tools_list_request)

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{
                 "code" => -32_020,
                 "message" => "Header mcp-method does not match request method"
               }
             }
    end

    test "rejects an mcp-name header disagreeing with params.name", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "something_else")
        |> post("/mcp", @list_sites_request)

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{
                 "code" => -32_020,
                 "message" => "Header mcp-name does not match params.name"
               }
             }
    end

    test "accepts a base64-encoded mcp-name header", %{conn: conn, token: t} do
      resp =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "=?base64?" <> Base.encode64("list_sites") <> "?=")
        |> post("/mcp", @list_sites_request)
        |> json_response(200)
        |> decode_text_content()

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => %{"sites" => [], "meta" => @first_page_meta}
                   }
                 ],
                 "isError" => false,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }
    end

    test "rejects a missing header", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> post("/mcp", @tools_list_request)

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{
                 "code" => -32_020,
                 "message" => "Missing required header: mcp-method"
               }
             }
    end

    test "rejects a missing _meta protocol version", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/list")
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/list",
          "params" => %{
            "_meta" => %{"io.modelcontextprotocol/clientCapabilities" => %{}}
          }
        })

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{
                 "code" => -32_602,
                 "message" =>
                   "Missing or invalid _meta field: io.modelcontextprotocol/protocolVersion"
               }
             }
    end

    test "rejects an unsupported version, naming what is supported", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", "1999-01-01")
        |> put_req_header("mcp-method", "tools/list")
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/list",
          "params" => %{
            "_meta" => %{
              "io.modelcontextprotocol/protocolVersion" => "1999-01-01",
              "io.modelcontextprotocol/clientCapabilities" => %{}
            }
          }
        })

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{
                 "code" => -32_022,
                 "message" => "Unsupported protocol version",
                 "data" => %{
                   "supported" => [@version],
                   "requested" => "1999-01-01"
                 }
               }
             }
    end

    test "rejects a non-object params", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/list")
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/list",
          "params" => "not-an-object"
        })

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{
                 "code" => -32_602,
                 "message" =>
                   "Missing or invalid _meta field: io.modelcontextprotocol/protocolVersion"
               }
             }
    end

    test "rejects a non-object _meta", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/list")
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/list",
          "params" => %{"_meta" => "not-an-object"}
        })

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{
                 "code" => -32_602,
                 "message" =>
                   "Missing or invalid _meta field: io.modelcontextprotocol/protocolVersion"
               }
             }
    end

    test "rejects a batch array with a token", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/list")
        |> put_req_header("content-type", "application/json")
        |> post(
          "/mcp",
          JSON.encode!([
            %{
              "jsonrpc" => "2.0",
              "id" => 1,
              "method" => "tools/list",
              "params" => %{
                "_meta" => @valid_client_meta
              }
            }
          ])
        )

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => nil,
               "error" => %{"code" => -32_600, "message" => "Invalid Request"}
             }
    end

    test "rejects a batch array without a token", %{conn: conn} do
      conn =
        conn
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/list")
        |> put_req_header("content-type", "application/json")
        |> post(
          "/mcp",
          JSON.encode!([
            %{
              "jsonrpc" => "2.0",
              "id" => 1,
              "method" => "tools/list",
              "params" => %{
                "_meta" => @valid_client_meta
              }
            }
          ])
        )

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => nil,
               "error" => %{"code" => -32_600, "message" => "Invalid Request"}
             }
    end

    test "a notification is an invalid request - this revision defines none", %{
      conn: conn,
      token: t
    } do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "notifications/progress")
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "method" => "notifications/progress",
          "params" => %{
            "_meta" => @valid_client_meta
          }
        })

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => nil,
               "error" => %{"code" => -32_600, "message" => "Invalid Request"}
             }
    end
  end

  describe "server/discover" do
    # A client picks a protocol version before it holds a token, and a bare 401
    # tells it nothing about which versions the server speaks.
    test "advertises versions, the tools capability and the server, without a token", %{
      conn: conn
    } do
      resp =
        conn
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "server/discover")
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "server/discover",
          "params" => %{
            "_meta" => @valid_client_meta
          }
        })
        |> json_response(200)

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "supportedVersions" => [@version],
                 "capabilities" => %{"tools" => %{}},
                 "instructions" =>
                   "#{Plausible.product_name()} MCP server. Use list_sites to discover the sites the authorized team can access, then query_stats to query their analytics.",
                 "resultType" => "complete",
                 "_meta" => @expected_meta,
                 "ttlMs" => :timer.minutes(5),
                 "cacheScope" => "public"
               }
             }
    end
  end

  describe "tools/list" do
    setup :insert_token

    test "returns the tools, with caching hints and the server identity", %{conn: conn, token: t} do
      resp =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/list")
        |> post("/mcp", @tools_list_request)
        |> json_response(200)

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "tools" => [
                   %{
                     "name" => "list_sites",
                     "title" => "List sites",
                     "description" =>
                       "List the sites (websites) you have access to. Returns each site's domain and timezone. " <>
                         "The list is paginated: to get the next page, pass `meta.after` from the result as `after`.",
                     "inputSchema" => JSONSchema.Utils.to_draft_2020_12(ListSites.input_schema()),
                     "annotations" => %{"readOnlyHint" => true}
                   },
                   %{
                     "name" => "query_stats",
                     "title" => "Query stats",
                     "description" =>
                       "Query a site's analytics. Accepts the same query as the #{Plausible.product_name()} Stats API v2 " <>
                         "(POST /api/v2/query, see https://plausible.io/docs/stats-api): `site_id` is a domain from list_sites. " <>
                         "Returns the results, along with the query as it was interpreted.",
                     "inputSchema" =>
                       JSONSchema.Utils.to_draft_2020_12(QueryStats.input_schema()),
                     "annotations" => %{"readOnlyHint" => true}
                   }
                 ],
                 "resultType" => "complete",
                 "_meta" => @expected_meta,
                 "ttlMs" => :timer.minutes(5),
                 "cacheScope" => "public"
               }
             }
    end
  end

  describe "tools/call" do
    setup :insert_token

    test "an unknown tool is a protocol error, not a tool error", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "made_up_tool")
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{
            "name" => "made_up_tool",
            "arguments" => %{},
            "_meta" => @valid_client_meta
          }
        })

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{"code" => -32_602, "message" => "Unknown tool"}
             }
    end
  end

  describe "tools/call list_sites" do
    setup :insert_token

    test "returns a page at a time", %{conn: conn, user: user, token: t} do
      [_oldest, middle, newest] = for _ <- 1..3, do: new_site(owner: user)

      first_page = call_list_sites_page(conn, t, %{"limit" => 2})

      assert Enum.map(first_page["sites"], & &1["domain"]) == [newest.domain, middle.domain]
      assert %{"after" => cursor, "limit" => 2} = first_page["meta"]

      second_page = call_list_sites_page(conn, t, %{"limit" => 2, "after" => cursor})

      assert length(second_page["sites"]) == 1
      assert second_page["meta"]["after"] == nil
    end

    test "returns the team's sites", %{conn: conn, user: user, token: t} do
      site = new_site(owner: user)

      resp =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "list_sites")
        |> post("/mcp", @list_sites_request)
        |> json_response(200)
        |> decode_text_content()

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => %{
                       "sites" => [%{"domain" => site.domain, "timezone" => site.timezone}],
                       "meta" => @first_page_meta
                     }
                   }
                 ],
                 "isError" => false,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }
    end

    test "non-object arguments are a tool error", %{conn: conn, token: t} do
      resp =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "list_sites")
        |> post("/mcp", put_in(@list_sites_request, ["params", "arguments"], "not an object"))
        |> json_response(200)

      assert resp["result"]["isError"] == true

      assert resp["result"]["content"] == [
               %{"type" => "text", "text" => "Tool arguments must be an object"}
             ]
    end

    test "returns an empty list when the team has no sites", %{conn: conn, token: t} do
      resp =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "list_sites")
        |> post("/mcp", @list_sites_request)
        |> json_response(200)
        |> decode_text_content()

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => %{"sites" => [], "meta" => @first_page_meta}
                   }
                 ],
                 "isError" => false,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }
    end

    test "does not leak another team's sites", %{conn: conn, user: user, token: t} do
      mine = new_site(owner: user)
      _theirs = new_site(owner: new_user())

      resp =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "list_sites")
        |> post("/mcp", @list_sites_request)
        |> json_response(200)
        |> decode_text_content()

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => %{
                       "sites" => [%{"domain" => mine.domain, "timezone" => mine.timezone}],
                       "meta" => @first_page_meta
                     }
                   }
                 ],
                 "isError" => false,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }
    end

    test "a grant lacking sites:read is 403, challenging for the scope it needs", %{
      conn: conn,
      user: user,
      team: team
    } do
      new_site(owner: user)

      token = Token.generate(:access).raw

      insert(:oauth_grant,
        user: user,
        team: team,
        access_token: token,
        scopes: [Scopes.stats_read()]
      )

      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "list_sites")
        |> post("/mcp", @list_sites_request)

      assert json_response(conn, 403) == %{"error" => "insufficient_scope"}

      assert [challenge] = get_resp_header(conn, "www-authenticate")

      assert challenge ==
               ~s(Bearer resource_metadata="#{PlausibleWeb.Endpoint.url()}/.well-known/oauth-protected-resource/mcp", scope="#{Scopes.sites_read()}", error="insufficient_scope")
    end

    test "serves a locked team", %{conn: conn, user: user, team: team, token: t} do
      site = new_site(owner: user)
      team |> Ecto.Changeset.change(locked: true) |> Plausible.Repo.update!()

      resp =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "list_sites")
        |> post("/mcp", @list_sites_request)
        |> json_response(200)
        |> decode_text_content()

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => %{
                       "sites" => [%{"domain" => site.domain, "timezone" => site.timezone}],
                       "meta" => @first_page_meta
                     }
                   }
                 ],
                 "isError" => false,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }
    end

    # The roles the tool declares have to match what listing sites actually
    # allows, so each one is exercised rather than assumed.
    test "serves every role the tool declares", %{conn: conn, user: owner, team: team} do
      site = new_site(owner: owner)

      for role <- [:viewer, :billing, :editor, :admin] do
        member = add_member(team, role: role)
        member_token = Token.generate(:access).raw
        insert(:oauth_grant, user: member, team: team, access_token: member_token)

        resp =
          conn
          |> recycle()
          |> put_req_header("authorization", "Bearer " <> member_token)
          |> put_req_header("mcp-protocol-version", @version)
          |> put_req_header("mcp-method", "tools/call")
          |> put_req_header("mcp-name", "list_sites")
          |> post("/mcp", @list_sites_request)
          |> json_response(200)
          |> decode_text_content()

        assert resp == %{
                 "jsonrpc" => "2.0",
                 "id" => 1,
                 "result" => %{
                   "content" => [
                     %{
                       "type" => "text",
                       "text" => %{
                         "sites" => [%{"domain" => site.domain, "timezone" => site.timezone}],
                         "meta" => @first_page_meta
                       }
                     }
                   ],
                   "isError" => false,
                   "resultType" => "complete",
                   "_meta" => @expected_meta
                 }
               }
      end
    end
  end

  describe "tools/call query_stats" do
    setup :insert_token

    test "returns the same results as the Stats API", %{conn: conn, user: user, token: t} do
      site = new_site(owner: user)

      populate_stats(site, [
        build(:pageview, user_id: 123, timestamp: ~N[2021-01-01 00:00:00]),
        build(:pageview, user_id: 123, timestamp: ~N[2021-01-01 00:25:00]),
        build(:pageview, timestamp: ~N[2021-01-01 00:00:00])
      ])

      resp =
        call_query_stats(conn, t, %{
          "site_id" => site.domain,
          "metrics" => ["visitors", "pageviews"],
          "date_range" => ["2021-01-01", "2021-01-31"]
        })
        |> json_response(200)
        |> decode_text_content()

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => %{
                       "results" => [%{"metrics" => [2, 3], "dimensions" => []}],
                       "meta" => %{},
                       "query" => %{
                         "site_id" => site.domain,
                         "metrics" => ["visitors", "pageviews"],
                         "date_range" => ["2021-01-01T00:00:00Z", "2021-01-31T23:59:59Z"],
                         "filters" => [],
                         "dimensions" => [],
                         "order_by" => [["visitors", "desc"]],
                         "include" => %{},
                         "pagination" => %{"offset" => 0, "limit" => 10_000}
                       }
                     }
                   }
                 ],
                 "isError" => false,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }
    end

    test "an invalid query is a tool error carrying the validation message", %{
      conn: conn,
      user: user,
      token: t
    } do
      site = new_site(owner: user)

      resp =
        call_query_stats(conn, t, %{
          "site_id" => site.domain,
          "metrics" => ["made_up_metric"],
          "date_range" => "all"
        })
        |> json_response(200)

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => ~s(#/metrics/0: Invalid metric "made_up_metric")
                   }
                 ],
                 "isError" => true,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }
    end

    test "a site of another team is not found", %{conn: conn, token: t} do
      theirs = new_site(owner: new_user())

      resp =
        call_query_stats(conn, t, %{
          "site_id" => theirs.domain,
          "metrics" => ["visitors"],
          "date_range" => "all"
        })
        |> json_response(200)

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" =>
                       "Site #{theirs.domain} not found. Use list_sites to see the sites you can query."
                   }
                 ],
                 "isError" => true,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }
    end

    test "a missing site_id is a tool error", %{conn: conn, token: t} do
      resp =
        call_query_stats(conn, t, %{"metrics" => ["visitors"], "date_range" => "all"})
        |> json_response(200)

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => "Missing site_id. Use list_sites to see the sites you can query."
                   }
                 ],
                 "isError" => true,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }
    end

    test "missing arguments are a missing site_id error", %{conn: conn, token: t} do
      resp =
        call_query_stats(conn, t, nil)
        |> json_response(200)

      assert resp["result"]["isError"] == true

      assert resp["result"]["content"] == [
               %{
                 "type" => "text",
                 "text" => "Missing site_id. Use list_sites to see the sites you can query."
               }
             ]
    end

    test "non-object arguments are a tool error", %{conn: conn, token: t} do
      resp =
        call_query_stats(conn, t, "not an object")
        |> json_response(200)

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => "Tool arguments must be an object"
                   }
                 ],
                 "isError" => true,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }
    end

    test "refuses a locked team", %{conn: conn, user: user, team: team, token: t} do
      site = new_site(owner: user)
      team |> Ecto.Changeset.change(locked: true) |> Plausible.Repo.update!()

      resp =
        call_query_stats(conn, t, %{
          "site_id" => site.domain,
          "metrics" => ["visitors"],
          "date_range" => "all"
        })
        |> json_response(200)

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" =>
                       "This team is locked due to missing active subscription. In order to use this tool, the team owner should subscribe to a suitable plan."
                   }
                 ],
                 "isError" => true,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }
    end

    test "a grant lacking stats:read is 403, challenging for the scope it needs", %{
      conn: conn,
      user: user,
      team: team
    } do
      site = new_site(owner: user)
      token = Token.generate(:access).raw

      insert(:oauth_grant,
        user: user,
        team: team,
        access_token: token,
        scopes: [Scopes.sites_read()]
      )

      conn =
        call_query_stats(conn, token, %{
          "site_id" => site.domain,
          "metrics" => ["visitors"],
          "date_range" => "all"
        })

      assert json_response(conn, 403) == %{"error" => "insufficient_scope"}

      assert get_resp_header(conn, "www-authenticate") == [
               ~s(Bearer resource_metadata="#{PlausibleWeb.Endpoint.url()}/.well-known/oauth-protected-resource/mcp", scope="#{Scopes.stats_read()}", error="insufficient_scope")
             ]
    end

    test "serves every role the tool declares", %{conn: conn, user: owner, team: team} do
      site = new_site(owner: owner)

      for role <- [:viewer, :billing, :editor, :admin] do
        member = add_member(team, role: role)
        member_token = Token.generate(:access).raw
        insert(:oauth_grant, user: member, team: team, access_token: member_token)

        resp =
          conn
          |> recycle()
          |> call_query_stats(member_token, %{
            "site_id" => site.domain,
            "metrics" => ["visitors"],
            "date_range" => ["2021-01-01", "2021-01-31"]
          })
          |> json_response(200)
          |> decode_text_content()

        assert resp == %{
                 "jsonrpc" => "2.0",
                 "id" => 1,
                 "result" => %{
                   "content" => [
                     %{
                       "type" => "text",
                       "text" => %{
                         "results" => [%{"metrics" => [0], "dimensions" => []}],
                         "meta" => %{},
                         "query" => %{
                           "site_id" => site.domain,
                           "metrics" => ["visitors"],
                           "date_range" => ["2021-01-01T00:00:00Z", "2021-01-31T23:59:59Z"],
                           "filters" => [],
                           "dimensions" => [],
                           "order_by" => [["visitors", "desc"]],
                           "include" => %{},
                           "pagination" => %{"offset" => 0, "limit" => 10_000}
                         }
                       }
                     }
                   ],
                   "isError" => false,
                   "resultType" => "complete",
                   "_meta" => @expected_meta
                 }
               }
      end
    end
  end

  describe "tools/call query_stats - feature access" do
    @describetag :ee_only

    setup :insert_token

    test "is available on a plan without the Stats API", %{conn: conn} do
      user = new_user() |> subscribe_to_enterprise_plan(paddle_plan_id: "123321", features: [])
      site = new_site(owner: user)
      token = Token.generate(:access).raw
      insert(:oauth_grant, user: user, team: team_of(user), access_token: token)

      resp =
        call_query_stats(conn, token, %{
          "site_id" => site.domain,
          "metrics" => ["visitors"],
          "date_range" => ["2021-01-01", "2021-01-31"]
        })
        |> json_response(200)
        |> decode_text_content()

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => %{
                       "results" => [%{"metrics" => [0], "dimensions" => []}],
                       "meta" => %{},
                       "query" => %{
                         "site_id" => site.domain,
                         "metrics" => ["visitors"],
                         "date_range" => ["2021-01-01T00:00:00Z", "2021-01-31T23:59:59Z"],
                         "filters" => [],
                         "dimensions" => [],
                         "order_by" => [["visitors", "desc"]],
                         "include" => %{},
                         "pagination" => %{"offset" => 0, "limit" => 10_000}
                       }
                     }
                   }
                 ],
                 "isError" => false,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }
    end

    test "refuses a custom property breakdown on a plan without custom properties", %{
      conn: conn,
      user: user,
      token: t
    } do
      site = user |> subscribe_to_starter_plan() |> then(&new_site(owner: &1))

      resp =
        call_query_stats(conn, t, %{
          "site_id" => site.domain,
          "metrics" => ["visitors"],
          "date_range" => "all",
          "dimensions" => ["event:props:author"]
        })
        |> json_response(200)

      assert %{
               "isError" => true,
               "content" => [
                 %{
                   "type" => "text",
                   "text" =>
                     "The owner of this site does not have access to the custom properties feature."
                 }
               ]
             } = resp["result"]
    end

    test "refuses a custom property filter on a plan without custom properties", %{
      conn: conn,
      user: user,
      token: t
    } do
      site = user |> subscribe_to_starter_plan() |> then(&new_site(owner: &1))

      resp =
        call_query_stats(conn, t, %{
          "site_id" => site.domain,
          "metrics" => ["visitors"],
          "date_range" => "all",
          "filters" => [["is", "event:props:author", ["John"]]]
        })
        |> json_response(200)

      assert %{
               "isError" => true,
               "content" => [
                 %{
                   "type" => "text",
                   "text" =>
                     "The owner of this site does not have access to the custom properties feature."
                 }
               ]
             } = resp["result"]
    end

    test "refuses revenue metrics on a plan without revenue goals", %{
      conn: conn,
      user: user,
      token: t
    } do
      site = user |> subscribe_to_starter_plan() |> then(&new_site(owner: &1))
      insert(:goal, site: site, event_name: "Purchase", currency: "EUR")

      resp =
        call_query_stats(conn, t, %{
          "site_id" => site.domain,
          "metrics" => ["total_revenue"],
          "date_range" => "all",
          "filters" => [["is", "event:goal", ["Purchase"]]]
        })
        |> json_response(200)

      assert %{
               "isError" => true,
               "content" => [
                 %{
                   "type" => "text",
                   "text" =>
                     "The owner of this site does not have access to the revenue metrics feature."
                 }
               ]
             } = resp["result"]
    end
  end

  describe "rate limiting (hourly)" do
    @describetag :ee_only
    setup [:insert_token, :avoid_hour_change]

    test "refuses a tool call once the team's hourly limit is spent", %{team: team, token: t} do
      team |> Ecto.Changeset.change(hourly_api_request_limit: 1) |> Plausible.Repo.update!()

      assert call_list_sites(t)["result"]["isError"] == false

      assert refused = call_list_sites_until_refused(t)

      assert [%{"type" => "text", "text" => message}] = refused["result"]["content"]

      assert message =~
               ~r/^Your team reached its hourly request limit \(1 per hour\)\. The limit resets in \d+ minutes?\.$/
    end

    test "a refused request still records when the grant was last used", %{
      user: user,
      team: team
    } do
      team |> Ecto.Changeset.change(hourly_api_request_limit: 0) |> Plausible.Repo.update!()

      ten_minutes_ago = :second |> NaiveDateTime.utc_now() |> NaiveDateTime.add(-10, :minute)
      token = Token.generate(:access).raw

      grant =
        insert(:oauth_grant,
          user: user,
          team: team,
          access_token: token,
          last_used_at: ten_minutes_ago
        )

      assert call_list_sites(token)["result"]["isError"] == true

      assert %{last_used_at: last_used_at} = Plausible.Repo.reload!(grant)
      assert NaiveDateTime.after?(last_used_at, ten_minutes_ago)
    end

    test "the rate limit is independent of team.hourly_api_request_limit for a plan without Stats API access",
         %{user: user, team: team, token: t} do
      subscribe_to_plan(user, "910427")

      assert {:error, :upgrade_required} =
               Plausible.Billing.Feature.StatsAPI.check_availability(team)

      team |> Ecto.Changeset.change(hourly_api_request_limit: 0) |> Plausible.Repo.update!()

      assert call_list_sites(t)["result"]["isError"] == false
    end

    test "tool calls spend the same hourly limit as Stats API requests", %{
      user: user,
      team: team,
      token: t
    } do
      team |> Ecto.Changeset.change(hourly_api_request_limit: 1) |> Plausible.Repo.update!()
      site = new_site(owner: user)
      api_key = insert(:api_key, user: user, team: team, scopes: ["stats:read:*"])

      build_conn()
      |> put_req_header("authorization", "Bearer #{api_key.key}")
      |> get(~p"/api/v1/stats/aggregate", %{"site_id" => site.domain})
      |> json_response(200)

      assert call_list_sites_until_refused(t)
    end

    test "requests other than tool calls do not spend the hourly limit", %{
      team: team,
      token: t
    } do
      team |> Ecto.Changeset.change(hourly_api_request_limit: 1) |> Plausible.Repo.update!()

      for _ <- 1..3 do
        build_conn()
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/list")
        |> post("/mcp", @tools_list_request)

        build_conn()
        |> put_req_header("authorization", "Bearer " <> t)
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 0,
          "method" => "initialize",
          "params" => %{"protocolVersion" => "2025-11-25", "capabilities" => %{}}
        })

        build_conn()
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> post("/mcp", %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

        build_conn()
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> post("/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})
      end

      assert call_list_sites(t)["result"]["isError"] == false
    end

    test "refuses a legacy tool call with a tool error", %{team: team, token: t} do
      team |> Ecto.Changeset.change(hourly_api_request_limit: 0) |> Plausible.Repo.update!()

      resp =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "list_sites", "arguments" => %{}}
        })
        |> json_response(200)

      assert %{
               "isError" => true,
               "content" => [
                 %{"type" => "text", "text" => "Your team reached its hourly request limit" <> _}
               ]
             } = resp["result"]
    end
  end

  describe "rate limiting (burst)" do
    # The burst limit uses fixed 10-second windows, so the counter can reset
    # during a test. A test that expects a refusal makes 2 * limit + 1 requests.
    # Then at least one request is refused, even if the counter resets.

    setup :insert_token

    @tag :ce_build_only
    test "accepts tool calls regardless of the hourly limit", %{team: team, token: t} do
      team |> Ecto.Changeset.change(hourly_api_request_limit: 0) |> Plausible.Repo.update!()

      assert call_list_sites(t)["result"]["isError"] == false
    end

    test "refuses a tool call over the burst limit with a tool error", %{token: t} do
      patch_env(PlausibleWeb.Api.RateLimit,
        legacy_per_user_hourly_request_limit: 600,
        burst_request_limit: 2,
        burst_period_seconds: 10
      )

      {allowed, rest} = Enum.split(for(_ <- 1..5, do: call_list_sites(t)), 2)

      assert Enum.all?(allowed, &(&1["result"]["isError"] == false))
      assert refused = Enum.find(rest, & &1["result"]["isError"])

      assert refused["result"]["content"] == [
               %{
                 "type" => "text",
                 "text" =>
                   "Too many requests in a short time. The limit is 2 per 10 seconds. Try again in a few seconds."
               }
             ]
    end

    test "refuses other requests over the burst limit with a plain 429", %{token: t} do
      patch_env(PlausibleWeb.Api.RateLimit,
        legacy_per_user_hourly_request_limit: 600,
        burst_request_limit: 2,
        burst_period_seconds: 10
      )

      responses =
        for _ <- 1..5 do
          build_conn()
          |> put_req_header("authorization", "Bearer " <> t)
          |> put_req_header("mcp-protocol-version", "2025-11-25")
          |> post("/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "ping"})
        end

      assert refused = Enum.find(responses, &(&1.status == 429))
      assert json_response(refused, 429) == %{"error" => "too_many_requests"}
    end

    test "applies to a user who is no longer a member of the team", %{user: user, team: team} do
      burst_limit(0)
      token = Token.generate(:access).raw
      insert(:oauth_grant, user: user, team: team, access_token: token)

      remove_from_team(user, team)

      assert json_response(list_tools(token), 429) == %{"error" => "too_many_requests"}
    end

    test "applies to a user who is now a guest of the team", %{user: user, team: team} do
      burst_limit(0)
      token = Token.generate(:access).raw
      insert(:oauth_grant, user: user, team: team, access_token: token)

      Plausible.Repo.get_by!(Plausible.Teams.Membership, user_id: user.id, team_id: team.id)
      |> Ecto.Changeset.change(role: :guest)
      |> Plausible.Repo.update!()

      assert json_response(list_tools(token), 429) == %{"error" => "too_many_requests"}
    end
  end

  defp burst_limit(limit) do
    patch_env(PlausibleWeb.Api.RateLimit,
      legacy_per_user_hourly_request_limit: 600,
      burst_request_limit: limit,
      burst_period_seconds: 10
    )
  end

  describe "unknown method" do
    setup :insert_token

    test "is 404 with -32601", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "resources/list")
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "resources/list",
          "params" => %{
            "_meta" => @valid_client_meta
          }
        })

      assert json_response(conn, 404) == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{"code" => -32_601, "message" => "Method not found"}
             }
    end
  end

  # The 2026-07-28 revision removed the standalone GET stream and sessions, so only
  # clients of earlier revisions send GET or DELETE. A server supporting only this
  # revision answers both with 405:
  # https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#earlier-streamable-http-revisions
  #
  # That is also what earlier revisions expect from a server without a GET stream
  # (https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#listening-for-messages-from-the-server)
  # or without client-terminated sessions
  # (https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#session-management).
  #
  # The response is exactly the same whatever the request carries: it is the
  # signal an older client relies on, so neither content negotiation nor
  # authentication gets to replace it.
  describe "GET /mcp and DELETE /mcp" do
    setup %{user: user, team: team} do
      insert(:oauth_grant, user: user, team: team, access_token: "valid-access-token")
      :ok
    end

    for method <- [:get, :delete],
        {request, headers} <- [
          {"without headers", []},
          # An earlier-revision client opens its GET stream accepting only `text/event-stream`:
          # https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#listening-for-messages-from-the-server
          {"accepting text/event-stream", [{"accept", "text/event-stream"}]},
          {"accepting application/json", [{"accept", "application/json"}]},
          {"accepting application/json and text/event-stream",
           [{"accept", "application/json, text/event-stream"}]},
          {"accepting anything", [{"accept", "*/*"}]},
          {"accepting text/html", [{"accept", "text/html"}]},
          {"with a valid token", [{"authorization", "Bearer valid-access-token"}]},
          {"with an unknown token", [{"authorization", "Bearer unknown-access-token"}]},
          # Session and resumption headers of earlier revisions are ignored:
          # https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http#earlier-streamable-http-revisions
          {"as sent by a 2025-11-25 client",
           [
             {"accept", "text/event-stream"},
             {"authorization", "Bearer valid-access-token"},
             {"mcp-protocol-version", "2025-11-25"},
             {"mcp-session-id", "1868a90c"},
             {"last-event-id", "42"}
           ]}
        ] do
      test "#{method} #{request} answers 405", %{conn: conn} do
        conn =
          unquote(headers)
          |> Enum.reduce(conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)
          |> dispatch(@endpoint, unquote(method), "/mcp")

        assert conn.status == 405

        assert [
                 {"content-type", "application/json; charset=utf-8"},
                 {"cache-control", "max-age=0, private, must-revalidate"},
                 {"x-request-id", _request_id},
                 {"access-control-allow-credentials", "true"},
                 {"access-control-allow-origin", "*"},
                 {"access-control-expose-headers", ""},
                 # A 405 names the methods the resource supports:
                 # https://www.rfc-editor.org/rfc/rfc9110#name-405-method-not-allowed
                 {"allow", "POST"}
               ] = conn.resp_headers

        assert conn.resp_body ==
                 ~s({"error":"method_not_allowed","error_description":"Use POST for MCP."})
      end
    end
  end

  describe "end to end flow" do
    setup [:create_site, :log_in]

    test "app can be authorized, the acquired token works for listing sites, stops working when revoked",
         %{
           conn: conn,
           site: site
         } do
      client_id = "https://client.example.com/oauth-metadata"
      redirect_uri = "https://client.example.com/callback"

      stub_dns()

      Req.Test.stub(Plausible.OAuth.CIMD, fn conn ->
        Plug.Conn.send_resp(
          conn,
          200,
          JSON.encode!(%{
            "client_id" => client_id,
            "redirect_uris" => [redirect_uri],
            "client_name" => "Test Client"
          })
        )
      end)

      verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
      challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)
      resource = ProtectedResources.get_resource_url(ProtectedResources.mcp())

      html =
        conn
        |> get(
          "/login/oauth/authorize?" <>
            URI.encode_query(%{
              "client_id" => client_id,
              "redirect_uri" => redirect_uri,
              "response_type" => "code",
              "code_challenge" => challenge,
              "code_challenge_method" => "S256",
              "scope" => "sites:read:*",
              "resource" => resource
            })
        )
        |> html_response(200)

      redirect =
        conn
        |> post("/login/oauth/authorize", %{
          "signed_request" => text_of_attr(html, "input[name=signed_request]", "value"),
          "team" => text_of_attr(html, "input[name=team]", "value"),
          "action" => "approve"
        })
        |> redirected_to(302)

      assert [base, query] = String.split(redirect, "?")
      assert base == redirect_uri

      params = URI.decode_query(query)
      code = params["code"]

      %{"access_token" => access_token, "token_type" => "Bearer"} =
        build_conn()
        |> post("/login/oauth/token", %{
          "grant_type" => "authorization_code",
          "client_id" => client_id,
          "code" => code,
          "code_verifier" => verifier,
          "redirect_uri" => redirect_uri,
          "resource" => resource
        })
        |> json_response(200)

      resp =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> access_token)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "list_sites")
        |> post("/mcp", @list_sites_request)
        |> json_response(200)
        |> decode_text_content()

      assert resp == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "result" => %{
                 "content" => [
                   %{
                     "type" => "text",
                     "text" => %{
                       "sites" => [%{"domain" => site.domain, "timezone" => site.timezone}],
                       "meta" => @first_page_meta
                     }
                   }
                 ],
                 "isError" => false,
                 "resultType" => "complete",
                 "_meta" => @expected_meta
               }
             }

      {:ok, grant} = OAuth.find_access_token(access_token, ProtectedResources.mcp())
      OAuth.revoke_grant(grant)

      revoked =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> access_token)
        |> put_req_header("mcp-protocol-version", @version)
        |> put_req_header("mcp-method", "tools/call")
        |> put_req_header("mcp-name", "list_sites")
        |> post("/mcp", @list_sites_request)

      assert json_response(revoked, 401) == %{"error" => "invalid_token"}
    end
  end

  describe "legacy versions" do
    setup :insert_token

    test "initialize without a protocol version header", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 0,
          "method" => "initialize",
          "params" => %{"protocolVersion" => "2025-11-25", "capabilities" => %{}}
        })

      assert %{
               "result" => %{
                 "protocolVersion" => "2025-11-25",
                 "capabilities" => %{"tools" => %{}}
               }
             } =
               json_response(conn, 200)
    end

    test "initialize with an unsupported version offers the latest legacy version", %{
      conn: conn,
      token: t
    } do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 0,
          "method" => "initialize",
          "params" => %{"protocolVersion" => "2025-03-26", "capabilities" => %{}}
        })

      assert %{"result" => %{"protocolVersion" => "2025-11-25"}} = json_response(conn, 200)
    end

    test "accepts a notification", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> post("/mcp", %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

      assert response(conn, 202) == ""
    end

    test "lists tools", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> post("/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})

      assert %{"result" => %{"tools" => [_ | _]}} = json_response(conn, 200)
    end

    test "rejects a request without a protocol version header", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> post("/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})

      assert %{"id" => 1, "error" => %{"code" => -32_020}} = json_response(conn, 400)
    end

    test "rejects a notification without a protocol version header", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> post("/mcp", %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

      assert %{"error" => %{"code" => -32_020}} = json_response(conn, 400)
    end

    test "returns JSON-RPC errors with HTTP 200", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", "2025-11-25")
        |> post("/mcp", %{
          "jsonrpc" => "2.0",
          "id" => 1,
          "method" => "tools/call",
          "params" => %{"name" => "unknown_tool", "arguments" => %{}}
        })

      assert %{"id" => 1, "error" => %{"code" => -32_602}} = json_response(conn, 200)
    end

    test "rejects an unknown protocol version header", %{conn: conn, token: t} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", "2024-11-05")
        |> post("/mcp", %{"jsonrpc" => "2.0", "id" => 1, "method" => "tools/list"})

      assert json_response(conn, 400) == %{
               "jsonrpc" => "2.0",
               "id" => 1,
               "error" => %{
                 "code" => -32_022,
                 "message" => "Unsupported protocol version",
                 "data" => %{
                   "supported" => ["2026-07-28", "2025-11-25"],
                   "requested" => "2024-11-05"
                 }
               }
             }
    end

    test "rejects a notification with an unknown protocol version header", %{
      conn: conn,
      token: t
    } do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> t)
        |> put_req_header("mcp-protocol-version", "2024-11-05")
        |> post("/mcp", %{"jsonrpc" => "2.0", "method" => "notifications/initialized"})

      assert %{"error" => %{"code" => -32_022}} = json_response(conn, 400)
    end
  end

  defp insert_token(%{user: user, team: team}) do
    token = Token.generate(:access).raw
    insert(:oauth_grant, user: user, team: team, access_token: token)

    {:ok, token: token}
  end

  defp avoid_hour_change(_context) do
    ms_to_next_hour = :timer.hours(1) - rem(System.system_time(:millisecond), :timer.hours(1))
    if ms_to_next_hour < :timer.seconds(5), do: Process.sleep(ms_to_next_hour + 100)
    :ok
  end

  defp remove_from_team(user, team) do
    Plausible.Repo.get_by!(Plausible.Teams.Membership, user_id: user.id, team_id: team.id)
    |> Plausible.Repo.delete!()
  end

  defp list_tools(token) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("mcp-protocol-version", @version)
    |> put_req_header("mcp-method", "tools/list")
    |> post("/mcp", @tools_list_request)
  end

  defp assert_invalid_token(conn) do
    assert json_response(conn, 401) == %{"error" => "invalid_token"}
    assert [challenge] = get_resp_header(conn, "www-authenticate")
    assert challenge =~ ~s(error="invalid_token")
  end

  defp call_list_sites_page(conn, token, arguments) do
    conn
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("mcp-protocol-version", @version)
    |> put_req_header("mcp-method", "tools/call")
    |> put_req_header("mcp-name", "list_sites")
    |> post("/mcp", put_in(@list_sites_request, ["params", "arguments"], arguments))
    |> json_response(200)
    |> decode_text_content()
    |> get_in(["result", "content", Access.at(0), "text"])
  end

  defp call_list_sites(token) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("mcp-protocol-version", @version)
    |> put_req_header("mcp-method", "tools/call")
    |> put_req_header("mcp-name", "list_sites")
    |> post("/mcp", @list_sites_request)
    |> json_response(200)
  end

  defp call_list_sites_until_refused(token) do
    flush_api_request_log()

    eventually(fn ->
      response = call_list_sites(token)
      {response["result"]["isError"], response}
    end)
  end

  defp call_query_stats(conn, token, arguments) do
    conn
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("mcp-protocol-version", @version)
    |> put_req_header("mcp-method", "tools/call")
    |> put_req_header("mcp-name", "query_stats")
    |> post("/mcp", %{
      "jsonrpc" => "2.0",
      "id" => 1,
      "method" => "tools/call",
      "params" => %{
        "name" => "query_stats",
        "arguments" => arguments,
        "_meta" => @valid_client_meta
      }
    })
  end

  # Tools return JSON as text. Decoding it lets a test compare the payload as
  # data, regardless of the order the server encoded its keys in.
  defp decode_text_content(resp) do
    update_in(resp, ["result", "content"], fn content ->
      Enum.map(content, &Map.update!(&1, "text", fn text -> JSON.decode!(text) end))
    end)
  end
end
