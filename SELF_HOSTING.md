# Self-hosting the Postgres-only fork

This fork runs Plausible Community Edition with PostgreSQL as its only database.
Everything else (dashboard, tracker, Stats API, imports and exports, email reports)
is upstream CE. Upstream's [configuration docs](https://github.com/plausible/community-edition/wiki/configuration)
apply, except for the `CLICKHOUSE_*` variables, which are ignored.

## Requirements

- Docker with the compose plugin, on amd64 or arm64 (e.g. a Raspberry Pi 4/5 or an ARM VPS).
- About 1 GB of RAM for the app and Postgres together on a small site; the compose file assumes a
  4 GB server and can be scaled down (see [Tuning](#tuning)).
- PostgreSQL 17. The compose file runs it for you. Other versions are not tested.

## Install

```sh
git clone https://github.com/dallergy/plausible-rust plausible && cd plausible
cp .env.example .env
# fill in BASE_URL, SECRET_KEY_BASE and POSTGRES_PASSWORD (the file says how)
docker compose up -d
```

The dashboard is on `http://<server>:8000`; register the first account there. Put a reverse
proxy with TLS in front of it (Caddy, nginx, Traefik) for a public `BASE_URL`, or see upstream's
[reverse proxy guide](https://github.com/plausible/community-edition/wiki/reverse-proxy).

The app creates and migrates its database on every start, so there is no separate setup step.

## Images and versions

`ghcr.io/dallergy/plausible-rust` is published for `linux/amd64` and `linux/arm64`:

| Tag | What it is |
| --- | --- |
| `latest` | the newest release (what `docker-compose.yml` uses) |
| `v3.2.2-pg.1`, ... | one release; the version follows upstream CE, `-pg.N` counts this fork's releases on top of it |
| `edge` | the current `master` branch, not a release |
| `sha-<commit>` | one exact build |

To stay on a release until you choose to move, replace `latest` with its version in
`docker-compose.yml`.

## Upgrade

```sh
docker compose exec postgres pg_dump -U plausible -Fc plausible > plausible-$(date +%F).dump   # backup first
docker compose pull
docker compose up -d
```

Migrations run when the app starts. Read the [changelog](CHANGELOG.md) before upgrading across releases.

## Moving from upstream Plausible CE (ClickHouse)

The Postgres schema of this fork is CE v3.2.2's plus the analytics tables, so your accounts,
sites, goals and settings can come along as they are. Stats live in ClickHouse upstream and
move over with CE's own CSV export and import:

1. Upgrade your CE instance to v3.2.2 if it is older.
2. In CE, for each site: *Site Settings → Imports & Exports → Export data*, and download the zip.
3. Dump CE's Postgres database:
   `docker compose exec plausible_db pg_dump -U postgres -Fc plausible_db > ce.dump`
4. Start this fork's Postgres only (`docker compose up -d postgres`) and restore the dump into it:
   `docker compose exec -T postgres pg_restore -U plausible -d plausible --no-owner --no-acl < ce.dump`
5. Start everything (`docker compose up -d`). The app adds its analytics tables on start.
6. For each site: *Site Settings → Imports & Exports → Import data → CSV*, and upload the files
   from the zip.

CSV-imported stats behave like any import in Plausible: they are kept per day and per dimension
and are combined with native stats on the dashboard. Set `SECRET_KEY_BASE` to the value CE used,
or existing sessions, 2FA secrets and integrations stop working.

## Backups

All data is in one Postgres database:

```sh
docker compose exec postgres pg_dump -U plausible -Fc plausible > plausible.dump
# restore into an empty database:
docker compose exec -T postgres pg_restore -U plausible -d plausible --clean --if-exists < plausible.dump
```

## Tuning

Postgres settings are in `docker-compose.yml` and default to a 4 GB server. On other machines set
these in `.env`:

| Variable | Default | Guidance |
| --- | --- | --- |
| `PG_SHARED_BUFFERS` | `1GB` | about 25% of RAM |
| `PG_EFFECTIVE_CACHE_SIZE` | `3GB` | about 70% of RAM |
| `PG_WORK_MEM` | `32MB` | memory per sort or hash in a query |
| `PG_MAX_WORKERS` | `8` | about 2 × CPU cores |
| `PG_PARALLEL_PER_GATHER` | `4` | CPU cores used by one query |

The app has a few settings of its own (upstream's apply too):

| Variable | Default | What it does |
| --- | --- | --- |
| `STATS_POOL_SIZE` | `10` | database connections for dashboard queries |
| `INGEST_POOL_SIZE` | `3` | database connections for writing events |
| `INGEST_FLUSH_INTERVAL_MS` | `5000` | how often buffered events are written |
| `INGEST_MAX_BUFFER_ROWS` | `10000` | buffered events that trigger an early write |
| `STATS_QUERY_TIMEOUT_MS` | `60000` | how long one dashboard query may run |
| `STATS_CACHE_LIVE_TTL_MS` | `10000` | how long a result for a range that includes today is reused |
| `STATS_CACHE_PAST_TTL_MS` | `600000` | the same, for ranges entirely in the past |
| `STATS_CACHE_STALE_TTL_MS` | `900000` | after that, how long a result over more than a day is still shown while it is recomputed in the background; `0` turns this off |
| `DATABASE_PREPARE` | `named` | `unnamed` when connecting through PgBouncer in transaction mode |

## What to expect

On a 4 vCPU server with a year of a mid-sized site (2 million visits, 11 million events), measured
with `bench/` in CI:

- Ingestion: about 3,600 to 4,400 events per second.
- Memory: about 150 MB for the app when idle.
- Dashboard for the last 30 days: under 2 seconds on first load, then about 40 ms.
- Dashboard for the last 12 months: the first load after a restart takes about 30 seconds until
  every panel is filled (each panel takes 1 to 8 seconds, and they share the CPU), because Postgres
  counts unique visitors over every row of the year. Later loads take about 35 ms: they come from
  the cache, which refreshes in the background. ClickHouse is much faster at this; if 12 month dashboards
  of a site of this size matter more than running a single database, use upstream CE.

Smaller sites are proportionally faster.
