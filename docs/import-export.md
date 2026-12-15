# Import and export (crate `pl-io`)

Port of Plausible CE's CSV export, CSV import, Google Analytics 4 import and `site_imports`
lifecycle to Postgres, plus a one-time ClickHouse → Postgres data migration.
Upstream reference: plausible/analytics at `602db3a`.

## What is byte-compatible

| Piece | Status | Upstream source |
| --- | --- | --- |
| Archive name `<domain with . as _>_<YYYYMMDD>.zip`, `Content-Disposition` | identical | `Plausible.Exports.archive_filename/2`, `content_disposition/1` |
| Zip layout (stored entries, data descriptors, flags `0x0808`, made-by 52, attrs `0o100644`, comment `Created by Zstream`) | identical bytes for the same entry time and contents | `Zstream` (`zip64: false`) |
| Entry order (alphabetical) and names `imported_<table>_<first>_<last>.csv` | identical | `export_queries/2` (small Elixir map → sorted keys) |
| CSV dialect: header and strings and dates quoted, `"` doubled, integers bare, `\n` | identical | ClickHouse `CSVWithNames` |
| Column sets and order per file (11 files, incl. `imported_custom_props`) | identical | export queries / `CSVImporter` input structures |
| Row order | date, then every column (text in byte order) | upstream orders by date only, so ties differ |
| Counts | exact `count(DISTINCT)` | upstream `uniq()` is approximate (under 2 % off) |

So a Rust export imports into CE, a CE export imports here, and the same data exported twice
gives the same bytes. Upstream's own export → import test values (`author`/`Marko Saric`
43 visitors 57 events, 1745 imported pageviews) are asserted in `tests/golden.rs`.

## CSV import rules (as CE)

- File names: `imported_<table>_YYYYMMDD_YYYYMMDD.csv` or `<table>_…`; anything else is rejected.
  `imported_custom_props_*` is exported but never imported. A CE zip may be uploaded as is.
- Columns are matched by header name in any order; missing columns get 0 / `''`; unknown
  columns are skipped; quoted or bare cells; UTF-8 BOM and `\r\n` accepted.
- Only rows with `start <= date <= end` of the (clamped) import window are kept.
- Window: min/max of the file-name dates, clamped by `Imported.clamp_dates/4` against completed
  imports and the first native pageview day (CE quirks kept, see `names.rs` tests).
- One import per site at a time (`import_in_progress`). Any malformed cell fails the import
  and nothing is kept (one transaction, CE purges instead).
- After success `has_scroll_depth` is set if any page row has scroll data, and
  `sites.stats_start_date` is cleared.

## Jobs (CE names on `oban_jobs`)

| Worker | Queue | Args |
| --- | --- | --- |
| `Plausible.Workers.ExportAnalytics` | `analytics_exports` | `storage: "local"`, `site_id`, `email_to`, `local_path` |
| `Plausible.Workers.ImportAnalytics` | `analytics_imports` | `import_id` + importer args (CSV: `uploads[{filename, local_path}]`, `storage`; GA4: `property`, dates, tokens, optional `resume_from_dataset/offset`) |
| `Plausible.Workers.LocalImportAnalyticsCleaner` | `analytics_imports` | `import_id`, `paths` (runs 1 h later, waits while the import runs) |
| `Plausible.Workers.NotifyExportedAnalytics` | enqueued after export | export args + `status` (mail worker lives in the server) |

Exports go to `$DATA_DIR/plausible-exports/<site_id>`, uploads to `$DATA_DIR/plausible-imports/<site_id>/`.
Only local storage is supported (CE EE's S3 path is not ported).

## Google Analytics 4

Same OAuth scope, endpoints, 9 report requests (dimensions, metrics, `bounces = sessions -
engagedSessions`, event filter), 200 000-row pages, value mappings (browsers, OS, devices,
sources, event names, `(not set)` handling) and 65-minute resume after rate limits as CE.
Not yet ported: GA4 city name → GeoNames id (`Location.get_city/2`); cities import as 0.

## ClickHouse → Postgres migration

`plausible-io migrate-clickhouse [--site <id>]… [--force]` with `CLICKHOUSE_DATABASE_URL`
(CE's variable) and `DATABASE_URL` pointing at the CE Postgres database. Copies `events_v2`,
`sessions_v2 FINAL` (sign = 1) and the `imported_*` tables per site via `TabSeparated` →
`COPY`. Not yet run against a live ClickHouse; conversions are unit-tested.

## HTTP API (`plausible-server/src/io_routes.rs`, site owner/admin only)

| Route | Result |
| --- | --- |
| `GET /api/sites/:domain/imports` | `[{id, source, label, start_date, end_date, status, progress, pageviews, error}]` |
| `POST /api/sites/:domain/imports/csv` (multipart `files[]`: CSVs or a CE zip) | `{import_id, start_date, end_date, clamped}` or 422 `{error: invalid_filename \| no_files \| no_time_window \| import_in_progress}` |
| `DELETE /api/sites/:domain/imports/:id` | cancels its jobs, purges its rows, deletes it |
| `POST …/imports/ga4/authorize` → Google → `GET /auth/google/callback` | sets an encrypted 10-minute cookie, redirects to `/:domain/settings/imports-exports?ga4=pick` |
| `GET …/imports/ga4/properties`, `POST …/imports/ga4 {property}` | property list; start import (401 `ga4_session_expired` when the cookie is gone) |
| `POST …/exports`, `GET …/exports/latest`, `GET …/exports/latest/download` | start (422 `no_data`), status `{status, filename, size_bytes, download_url}`, the zip |

Mail: export ready/failed and CSV import done/failed use the `pl-mail` templates (CE subjects).

## CLI

```
plausible-io export <site_id> <out.zip> [--mtime "YYYY-MM-DD HH:MM:SS"]
plausible-io import <site_id> <files or export.zip>...
plausible-io migrate-clickhouse [--site <id>]... [--force]
```

## Tests

`cargo test -p pl-io` runs unit tests. The end-to-end test needs Postgres (fixtures are vendored in `fixtures/`):

```
PL_TEST_DATABASE_URL=postgres://… cargo test -p pl-io --test golden
```

It loads upstream's markosaric fixture, exports, checks upstream's asserted values, checks the
export is deterministic, imports the zip into a second site and compares every table row for row.
