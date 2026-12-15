#!/usr/bin/env bash
# Checks the self-hosting setup end to end with docker compose:
#
#   .github/compose-test.sh fresh   <image>
#     a new install: empty database, migrations, ingest, dashboard API
#
#   .github/compose-test.sh upgrade <old-image> <new-image>
#     stats recorded by <old-image> are still there after switching the same
#     database to <new-image>, and ingestion keeps working
#
# Uses docker-compose.yml from the repository with only the image swapped.
set -euo pipefail

cd "$(dirname "$0")/.."
export COMPOSE_PROJECT_NAME=composetest
DOMAIN=compose.example.com
BASE=http://localhost:8000

if [ ! -f .env ]; then
  cat > .env <<ENV
BASE_URL=$BASE
SECRET_KEY_BASE=$(openssl rand -base64 48 | tr -d '\n')
POSTGRES_PASSWORD=$(openssl rand -hex 16)
PG_SHARED_BUFFERS=256MB
ENV
fi

use_image() {
  sed "s#image: ghcr.io/.*#image: $1#" docker-compose.yml > compose.test.yml
  echo "--- using $1"
}
dc() { docker compose -f compose.test.yml "$@"; }
psqlc() { dc exec -T postgres psql -U plausible -d plausible -v ON_ERROR_STOP=1 -tA "$@"; }

up() {
  dc up -d
  for _ in $(seq 1 90); do
    if curl -fsS "$BASE/api/system/health/ready" > /dev/null 2>&1; then
      echo "--- ready"
      return 0
    fi
    sleep 2
  done
  dc logs plausible | tail -100
  exit 1
}

create_site() {
  dc exec -T plausible /app/bin/plausible rpc '
    pw = "Compose-test-password-#{System.unique_integer([:positive])}"
    user = Plausible.Repo.insert!(Plausible.Auth.User.new(%{name: "Compose", email: "compose@example.com", password: pw, password_confirmation: pw}))
    {:ok, %{site: site}} = Plausible.Sites.create(user, %{"domain" => "'"$DOMAIN"'", "timezone" => "Europe/Berlin"})
    Plausible.Repo.update!(Plausible.Site.make_public(site))
    IO.puts("site #{site.id} created")
  '
}

stored() {
  psqlc -c "SELECT count(*) FROM events_v2 e JOIN sessions_v2 s USING (site_id, session_id) WHERE e.pathname = '$1'"
}

# the site cache picks up new sites within a minute, so keep sending
ingest() {
  local path=$1
  for _ in $(seq 1 30); do
    curl -sS -o /dev/null -X POST "$BASE/api/event" \
      -H 'Content-Type: application/json' \
      -H 'User-Agent: Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36' \
      -H "X-Forwarded-For: 203.0.113.$((RANDOM % 200 + 1))" \
      -d '{"n":"pageview","u":"https://'"$DOMAIN$path"'","d":"'"$DOMAIN"'","r":"https://news.ycombinator.com/"}'
    sleep 4
    if [ "$(stored "$path")" -ge 1 ]; then
      echo "--- $path stored"
      return 0
    fi
  done
  dc logs plausible | tail -100
  exit 1
}

# the public dashboard API: the same queries the dashboard runs
dashboard() {
  local q=$1 body
  for ep in "top-stats?$q" "main-graph?$q&metric=visitors" "sources?$q" "pages?$q" "countries?$q"; do
    body=$(curl -fsS "$BASE/api/stats/$DOMAIN/$ep") || { echo "dashboard $ep failed"; dc logs plausible | tail -50; exit 1; }
    echo "    $ep: ${body:0:160}"
  done
}

expect_visitors() {
  local min=$1 n
  n=$(curl -fsS "$BASE/api/stats/$DOMAIN/top-stats?period=day" |
    python3 -c 'import json, sys; print(next(s["value"] for s in json.load(sys.stdin)["top_stats"] if s["name"].lower().endswith("visitors")))')
  echo "--- unique visitors today: $n"
  [ "$n" -ge "$min" ] || { echo "expected at least $min visitors"; exit 1; }
}

expect_migrated() {
  local want got
  want=$(ls priv/repo/migrations | sort | tail -1 | cut -d_ -f1)
  got=$(psqlc -c "SELECT max(version) FROM schema_migrations")
  [ "$want" = "$got" ] || { echo "schema_migrations at $got, expected $want"; exit 1; }
  want=$(ls priv/ingest_repo/migrations | sort | tail -1 | cut -d_ -f1)
  got=$(psqlc -c "SELECT max(version) FROM ingest_schema_migrations")
  [ "$want" = "$got" ] || { echo "ingest_schema_migrations at $got, expected $want"; exit 1; }
  echo "--- migrations up to date"
}

case ${1:-} in
  fresh)
    use_image "$2"
    dc down -v --remove-orphans 2> /dev/null || true
    up
    expect_migrated
    create_site
    ingest /fresh
    expect_visitors 1
    dashboard "period=day"
    dashboard "period=12mo&interval=month"
    # a restart keeps everything
    dc restart plausible
    up
    expect_visitors 1
    ;;
  upgrade)
    use_image "$2"
    dc down -v --remove-orphans 2> /dev/null || true
    up
    create_site
    ingest /before-upgrade
    # let the write buffers flush everything before stopping
    sleep 6
    use_image "$3"
    up
    expect_migrated
    [ "$(stored /before-upgrade)" -ge 1 ] || { echo "data from before the upgrade is gone"; exit 1; }
    echo "--- data from before the upgrade is still there"
    ingest /after-upgrade
    expect_visitors 2
    dashboard "period=day"
    dashboard "period=12mo&interval=month"
    ;;
  *)
    echo "usage: $0 fresh <image> | upgrade <old-image> <new-image>"
    exit 2
    ;;
esac

dc down -v
echo "=== OK"
