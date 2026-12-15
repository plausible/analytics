# App JSON API (accounts, teams, sites)

Served by `plausible-rs` for the web UI. Session cookie `_plausible_session` (HttpOnly,
SameSite=Lax, 14 days from last use). Every non-GET request on a session sends
`x-csrf-token` from `GET /api/auth/csrf` or `me.csrf`. Errors: `{error}` or 422
`{errors: {field: [msg]}}`; 401 not logged in; 404 unknown or invisible site; 403 role too low.

## Accounts `/api/auth`
- `GET config` -> `{registration: open|invite_only|closed, first_launch, email_verification, mailer_configured, product_name}`
- `POST register {name, email, password, password_confirmation?, invitation_id?}` -> me
- `POST login {email, password}` -> me, or `{totp_required: true}`; then `POST totp/verify {code, remember_device}` or `POST totp/recovery {code}` -> me
- `POST logout`; `GET me` -> `{id, name, email, theme, email_verified, totp_enabled, previous_email, has_password, teams: [{identifier, name, role, setup_complete}], csrf}`
- `PUT me {name?, theme?}`; `PUT email {email, password}` (alias `me/email`), `POST me/email/cancel`; `PUT password {old_password, password}` (alias `me/password`); `POST delete {password}` (alias `DELETE me`)
- `POST verify-email {code}`, `POST verify-email/resend`
- `POST password-reset/request {email}`, `POST password-reset/confirm {token, password}` (link: `BASE_URL/password/reset?token=`)
- `GET sessions` -> `[{id, device, last_used_at, inserted_at, current}]`; `DELETE sessions/others`; `DELETE sessions/:id`
- `GET api-keys` -> `[{id, name, key_prefix, scopes, team, inserted_at}]`; `POST api-keys {name, team?}` -> `{key, key_prefix, name}` (shown once); `DELETE api-keys/:id`
- `POST totp/setup` -> `{secret, otpauth_uri}`; `POST totp/enable {code}` -> `{recovery_codes}`; `POST totp/disable {password}`; `POST totp/recovery-codes {password}` -> `{recovery_codes}`

## Teams and invitations
- `GET /api/teams`; `PUT /api/teams/:identifier {name}` (also completes team setup)
- `GET /api/teams/:id/members` -> `{members: [{user_id, email, name, role, inserted_at}], invitations: [{invitation_id, email, role, inserted_at}]}`
- `PUT|DELETE /api/teams/:id/members/:user_id {role}` (DELETE yourself = leave); `POST /api/teams/:id/invitations {email, role}`; `DELETE /api/teams/:id/invitations/:invitation_id`
- `GET /api/invitations` (alias `/api/sites/invitations`) -> `[{invitation_id, type: team|guest|transfer, role, site, team: {name, identifier}, inviter, email}]`
- `POST /api/invitations/:id/accept {team?}` (team = destination for transfers), `POST .../reject`

## Sites `/api/sites`
- `GET ?stats=24h&team=` -> `[{domain, timezone, role, pinned, team, public, visitors_24h, change, series[24]}]`
- `POST {domain, timezone, team?}`; `GET|PUT|DELETE /:domain`. GET -> `{domain, timezone, public, locked, role, guest, team, stats_start_date, native_stats_start_at, inserted_at, domain_changed_from, conversions_enabled, funnels_enabled, props_enabled, installation, has_imported_data}`; PUT takes `timezone, public, domain, *_enabled`
- `PUT /:d/pin {pinned}`; `POST /:d/reset-stats`; `PUT /:d/tracker {installation_type, outbound_links, file_downloads, ...}`
- `GET|POST /:d/goals`, `PUT|DELETE /:d/goals/:id`: `{id, event_name, page_path, display_name, currency, scroll_threshold, custom_props, goal_type}`
- `GET|POST /:d/funnels {name, steps: [goal_id] | [{goal_id}]}`, `GET|PUT|DELETE /:d/funnels/:id` -> `{id, name, steps: [{step_order, goal_id, display_name, event_name, page_path}]}`
- `GET|POST /:d/custom-props {prop}`, `DELETE /:d/custom-props/:prop` -> `[prop]`
- `GET|POST /:d/shared-links {name, password?}`, `PUT|DELETE /:d/shared-links/:slug` -> `[{slug, name, password_protected, url}]`
- `GET|POST /:d/shields/{ip|country|page|hostname}` (`{inet|country_code|page_path|hostname|value, description?}`), `DELETE .../:id`
- `GET|PUT /:d/email-reports` -> `{weekly: {recipients}|null, monthly, spike: {threshold, recipients}|null, drop}`
- `GET|POST /:d/plugin-tokens {description}` -> `{token, hint}`, `DELETE /:d/plugin-tokens/:id`
- `GET /:d/members` -> `{members: [{user_id, email, name, role, guest}], invitations}`; `POST /:d/invitations {email, role: viewer|editor}` (alias `members/invitations`); `PUT|DELETE /:d/members/:user_id`; `DELETE /:d/invitations/:id`
- `POST /:d/transfer {email}`; `POST /:d/change-team {team}`; `GET /:d/integrations/gsc` -> `{configured, connected, property, email}`

- `GET /api/stats/:domain/suggestions/prop_key?period=&date=&q=&auth=` -> `[{value, label}]` (most used prop keys, CE FilterSuggestions)

## Dashboard stats access and shared links
- `/api/v1/stats/*` without a Bearer key accepts a member's session, a shared link (`auth=<slug>`), or a public site.
- Periods: CE v1 ones plus `realtime` (last 30 minutes) and `all` (from the site's stats start).
- Metrics: visitors, visits, pageviews, events, bounce_rate, visit_duration, views_per_visit,
  conversion_rate, time_on_page, scroll_depth, percentage.
- `aggregate?compare=previous_period` adds `change` and `comparison_value` to each metric.
- `timeseries?interval=minute|hour|date|week|month`; labels are `YYYY-MM-DD` or
  `YYYY-MM-DD HH:MM:00` in the site timezone. Defaults: realtime minute, day hour, 6mo/12mo/year month.
- Breakdown properties add `visit:channel`, `event:goal` (goal display names) and
  `visit:entry_page_hostname`/`visit:exit_page_hostname`; `visit:region` and `visit:city` rows
  carry `region_name` / `city_name`. Filters accept `event:goal==Signup|Visit /pricing`.
- `GET /api/sites/:d/funnels/:id?period=...` -> definition plus `steps: [{name, visitors,
  conversion_rate, conversion_rate_step, dropoff, dropoff_percentage}]`, `all_visitors`,
  `entering_visitors(_percentage)`, `never_entering_visitors(_percentage)`.
- `GET /api/share/:domain?auth=<slug>` -> `{domain, timezone, public, shared_link, password_required}`
- `POST /api/share/:slug/auth {password}` sets a 24 h cookie for that link.
- Report unsubscribe links: `GET /sites/:domain/{weekly,monthly}-report/unsubscribe?email=`
