# API used by the UI

All calls are same-origin with the session cookie. Non-GET requests send `x-csrf-token` (from `GET /api/auth/csrf` or the `csrf` field of `/api/auth/me`).
Errors are `{"error": "..."}` or `{"errors": {"field": ["..."]}}`.

## Stats (CE Stats API v1)
`GET /api/v1/stats/aggregate|timeseries|breakdown|realtime/visitors` with `site_id`, `period`, `date`, `filters`, `with_imported`, `auth` (shared links).
Needed beyond CE v1: `period=realtime|all`, `interval=minute|hour|week`, properties `visit:channel`, `event:goal`, `event:props:<key>`, and breakdown metrics `conversion_rate`, `events`, `time_on_page`, `scroll_depth`. For region and city rows, the UI shows `<prop>_name` when the server sends it.

## Accounts
`/api/auth/`: `me` (GET, PUT), `login`, `logout`, `register`, `verify-email`, `verify-email/resend`, `password-reset/request`, `password-reset/confirm`, `password`, `email`, `totp/{setup,enable,disable,recovery-codes,verify}`, `sessions`, `sessions/others`, `api-keys[/:id]` and `delete`.

## Sites
`GET /api/sites?stats=24h` returns `[{domain, timezone, role, pinned, visitors_24h, change, series[24]}]`. There is also `POST /api/sites`, and `GET|PUT|DELETE /api/sites/:domain`.
Under `/api/sites/:domain/`: `pin`, `goals`, `funnels[/:id?period=]`, `custom-props`, `shared-links`, `members`, `members/invitations`, `shields/{ip,country,page,hostname}`, `email-reports`, `integrations/gsc`, `plugin-tokens`, `reset-stats` and `transfer`.

Property keys: `GET /api/stats/:domain/suggestions/prop_key?period=&date=&auth=` returning `[{value, label}]` (CE shape). The Properties tab uses it when the site has no property allowlist, so keys seen in the data still show, as in CE.
Invitations: `GET /api/sites/invitations`, and `POST .../:id/accept|reject`.

## Imports and exports (shapes agreed with the import thread)
- `GET /api/sites/:domain/imports` returns `[{id, source: csv|google_analytics_4|universal_analytics|noop, label, start_date, end_date, status, progress, pageviews, error}]`.
- `POST imports/csv` takes multipart `files[]`. It returns `{import_id, start_date, end_date, clamped}`, or 422 with `no_time_window|invalid_filename|import_in_progress`.
- `DELETE imports/:id`, and `POST imports/ga4/authorize` returning `{redirect_url}`.
- `POST exports`, then `GET exports/latest` returning `{status, filename, size_bytes, expires_at, download_url}`. The zip is at `GET exports/latest/download`.
- GA4: `POST imports/ga4/authorize` returns `{redirect_url}`. Google's callback (`GET /auth/google/callback`) then redirects to `/:domain/settings/imports-exports?ga4=pick`. The UI calls `GET imports/ga4/properties`, which returns `{accounts: [{name, properties: [{name, id}]}]}`, and then `POST imports/ga4 {property}`. A 401 `ga4_session_expired` means the user has to sign in with Google again.

The server's own reference is `docs/app-api.md`, and that is the source of truth. Since commit be76ad8 the client follows it: members and invitations are separate lists, team members live under `/api/teams/:id`, email reports use `{recipients}` objects, tracker options go to `PUT /:d/tracker` with CE field names, and `/api/invitations` has `type` set to team, guest or transfer.
Still needed from the server: `POST /api/sites/:d/integrations/gsc/authorize` returning `{redirect_url}`, per-step visitors for funnels, and the stats additions listed above.

Filter suggestions: `GET /api/stats/:domain/suggestions/:name?q=` and `.../custom-prop-values/:key?q=` (CE shape `[{value,label}]`), with a breakdown fallback for older servers. The chart header links to `GET /:domain/export` (CE CSV zip) with the current period and filters.

Saved segments: `GET/POST /api/:domain/segments`, `DELETE /api/:domain/segments/:id` (CE shapes; v2 filters in segment_data). Applied as `segment==<id>` in the v1 filters param. City and region filters from rows or suggestions use `visit:city_name` / `visit:region_name` so chips show names.

Google Search Console: `GET/PUT/DELETE /api/sites/:domain/google-search`, `POST .../google-search/authorize` (callback lands on `/:domain/settings/integrations?gsc=...`). Dashboard search terms: `GET /api/stats/:domain/google-search-terms`, shown as a "Search terms" tab in Sources when the filter is `visit:source==Google`; a single source filter also switches Sources to Referrers (`visit:referrer`).

Comparison: aggregate is called with CE's `comparison`, `compare_from`/`compare_to`, `match_day_of_week`; the dashed series uses the returned `comparison.{from,to}`. URL: `compare=off|year_over_year|custom`, `compare_from`, `compare_to`, `match_dow=off`. Exit pages detail shows `exit_rate`.
