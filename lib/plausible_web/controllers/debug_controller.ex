defmodule PlausibleWeb.DebugController do
  use PlausibleWeb, :controller
  use Plausible

  plug(PlausibleWeb.RequireAccountPlug)
  plug(PlausibleWeb.SuperAdminOnlyPlug)

  # Upstream lists recent queries from ClickHouse's `system.query_log`.
  # Postgres has no per-query log with that metadata, so the page is empty;
  # use `pg_stat_statements` on the database to inspect query performance.
  def clickhouse(conn, _params) do
    render(conn, "clickhouse.html", queries: [])
  end
end
