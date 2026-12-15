//! Sites JSON API: list (with 24 h sparkline), create, settings, delete/reset, pins, goals,
//! funnels, custom props, shared links, shields, email reports and plugin tokens.
//! Tables, columns and validation messages follow CE.

use axum::extract::{Path, Query, State};
use axum::http::StatusCode;
use axum::routing::{delete, get, post, put};
use axum::{Json, Router};
use pl_db::sqlx;
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::HashMap;

use crate::access::{self, Role, SiteAccess};
use crate::accounts::iso;
use crate::api::AppState;
use crate::web::{ApiError, ApiResult, CurrentUser, Errors};
use crate::{crypto, teams};

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/sites", get(list_sites).post(create_site))
        .route(
            "/api/sites/{domain}",
            get(get_site).put(update_site).delete(delete_site_route),
        )
        .route("/api/sites/{domain}/pin", put(pin_site))
        .route("/api/sites/{domain}/reset-stats", post(reset_stats))
        .route("/api/sites/{domain}/tracker", put(update_tracker))
        .route(
            "/api/sites/{domain}/goals",
            get(list_goals).post(create_goal),
        )
        .route(
            "/api/sites/{domain}/goals/{id}",
            put(update_goal).delete(delete_goal),
        )
        .route(
            "/api/sites/{domain}/funnels",
            get(list_funnels).post(create_funnel),
        )
        .route(
            "/api/sites/{domain}/funnels/{id}",
            get(get_funnel).put(update_funnel).delete(delete_funnel),
        )
        .route(
            "/api/sites/{domain}/custom-props",
            get(list_props).post(add_prop),
        )
        .route(
            "/api/sites/{domain}/custom-props/{prop}",
            delete(remove_prop),
        )
        .route(
            "/api/sites/{domain}/shared-links",
            get(list_links).post(create_link),
        )
        .route(
            "/api/sites/{domain}/shared-links/{slug}",
            put(update_link).delete(delete_link),
        )
        .route(
            "/api/sites/{domain}/shields/{kind}",
            get(list_shields).post(add_shield),
        )
        .route(
            "/api/sites/{domain}/shields/{kind}/{id}",
            delete(delete_shield),
        )
        .route(
            "/api/sites/{domain}/email-reports",
            get(get_reports).put(put_reports),
        )
        .route(
            "/api/sites/{domain}/plugin-tokens",
            get(list_tokens).post(create_token),
        )
        .route(
            "/api/sites/{domain}/plugin-tokens/{id}",
            delete(delete_token),
        )
        .route("/api/sites/{domain}/integrations/gsc", get(gsc_status))
}

pub(crate) const NOW: &str = "now() AT TIME ZONE 'UTC'";

async fn notify(st: &AppState) {
    let _ = pl_db::notify_sites_changed(&st.pool).await;
}

/// Removes a site row now and queues deletion of its events, sessions and imports.
pub async fn delete_site(st: &AppState, site_id: i64) -> Result<(), ApiError> {
    sqlx::query("DELETE FROM sites WHERE id = $1")
        .bind(site_id)
        .execute(&st.pool)
        .await?;
    pl_db::jobs::enqueue(
        &st.pool,
        pl_db::jobs::Enqueue::new(
            "site_stats_removal",
            DELETE_DATA_WORKER,
            json!({ "site_id": site_id }),
        )
        .max_attempts(5),
    )
    .await?;
    notify(st).await;
    Ok(())
}

pub const DELETE_DATA_WORKER: &str = "Plausible.Workers.DeleteSiteData";

/// Job: drops a deleted (or reset) site's analytics rows in batches.
pub fn register_workers(runner: &mut pl_db::jobs::Runner, pool: sqlx::PgPool) {
    runner.register(DELETE_DATA_WORKER, move |job| {
        let pool = pool.clone();
        async move {
            let site_id = job.args["site_id"].as_i64().ok_or_else(|| anyhow::anyhow!("site_id"))?;
            let before: Option<String> = job.args["before"].as_str().map(str::to_string);
            for table in ["events_v2_raw", "sessions_v2_raw"] {
                let col = if table == "events_v2_raw" { "timestamp" } else { "start" };
                let sql = format!("DELETE FROM {table} WHERE site_id = $1 AND ($2::timestamp IS NULL OR {col} < $2::timestamp)");
                sqlx::query(&sql).bind(site_id).bind(before.as_deref()).execute(&pool).await?;
            }
            // Imported tables come from the import/export crate when present.
            let imported: Vec<String> = sqlx::query_scalar(
                "SELECT table_name::text FROM information_schema.tables WHERE table_schema = 'public' AND table_name LIKE 'imported\\_%'",
            )
            .fetch_all(&pool)
            .await?;
            if before.is_none() {
                for t in imported {
                    sqlx::query(&format!("DELETE FROM {t} WHERE site_id = $1")).bind(site_id).execute(&pool).await?;
                }
            }
            Ok(())
        }
    });
}

// ---------- list / create ----------

#[derive(Deserialize)]
struct ListQ {
    stats: Option<String>,
    team: Option<String>,
}

async fn list_sites(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Query(q): Query<ListQ>,
) -> ApiResult {
    type Row = (
        i64,
        String,
        String,
        String,
        Option<String>,
        Option<sqlx::types::time::PrimitiveDateTime>,
        Option<String>,
        bool,
    );
    let rows: Vec<Row> = sqlx::query_as(
        "SELECT s.id, s.domain, s.timezone, tm.role, gm.role, p.pinned_at, t.identifier::text, s.public
         FROM sites s
         JOIN team_memberships tm ON tm.team_id = s.team_id AND tm.user_id = $1
         JOIN teams t ON t.id = s.team_id
         LEFT JOIN guest_memberships gm ON gm.team_membership_id = tm.id AND gm.site_id = s.id
         LEFT JOIN site_user_preferences p ON p.site_id = s.id AND p.user_id = $1
         WHERE (tm.role <> 'guest' OR gm.id IS NOT NULL) AND ($2::text IS NULL OR t.identifier::text = $2)
         ORDER BY p.pinned_at DESC NULLS LAST, s.domain",
    )
    .bind(u.user_id)
    .bind(q.team.as_deref())
    .fetch_all(&st.pool)
    .await?;
    let ids: Vec<i64> = rows.iter().map(|r| r.0).collect();
    let mut series: HashMap<i64, ([i64; 24], i64, i64)> = HashMap::new();
    if q.stats.as_deref() == Some("24h") && !ids.is_empty() {
        let hourly: Vec<(i64, i32, i64)> = sqlx::query_as(
            "SELECT site_id, (23 - floor(extract(epoch FROM (now() AT TIME ZONE 'UTC' - timestamp)) / 3600))::int AS slot,
                    count(DISTINCT user_id)
             FROM events_v2_raw WHERE site_id = ANY($1) AND timestamp > now() AT TIME ZONE 'UTC' - interval '24 hours'
             GROUP BY 1, 2",
        )
        .bind(&ids)
        .fetch_all(&st.pool)
        .await?;
        for (sid, slot, n) in hourly {
            if (0..24).contains(&slot) {
                series.entry(sid).or_default().0[slot as usize] = n;
            }
        }
        let totals: Vec<(i64, i64, i64)> = sqlx::query_as(
            "SELECT site_id,
                    count(DISTINCT user_id) FILTER (WHERE timestamp > now() AT TIME ZONE 'UTC' - interval '24 hours'),
                    count(DISTINCT user_id) FILTER (WHERE timestamp <= now() AT TIME ZONE 'UTC' - interval '24 hours')
             FROM events_v2_raw WHERE site_id = ANY($1) AND timestamp > now() AT TIME ZONE 'UTC' - interval '48 hours'
             GROUP BY 1",
        )
        .bind(&ids)
        .fetch_all(&st.pool)
        .await?;
        for (sid, cur, prev) in totals {
            let e = series.entry(sid).or_default();
            e.1 = cur;
            e.2 = prev;
        }
    }
    let with_stats = q.stats.is_some();
    Ok(Json(json!(rows
        .into_iter()
        .map(|(id, domain, timezone, tr, gr, pinned, team, public)| {
            let role = if tr == "guest" { gr.unwrap_or_default() } else { tr };
            let mut v = json!({ "domain": domain, "timezone": timezone, "role": role, "pinned": pinned.is_some(), "team": team, "public": public });
            if with_stats {
                let (s, cur, prev) = series.get(&id).copied().unwrap_or_default();
                v["visitors_24h"] = json!(cur);
                v["change"] = json!(if prev == 0 { if cur == 0 { Some(0) } else { None } } else { Some(((cur - prev) as f64 / prev as f64 * 100.0).round() as i64) });
                v["series"] = json!(s);
            }
            v
        })
        .collect::<Vec<_>>())))
}

/// CE `Site.clean_domain` + `validate_domain`: lowercase, trim, drop the scheme, slashes at
/// both ends and a leading "www."; then letters, digits, "-._/\\:" only, no URI reserved chars.
pub fn clean_domain(input: &str) -> Result<String, String> {
    let d = input.to_lowercase();
    let d = d.trim();
    let d = d.strip_prefix("http://").unwrap_or(d);
    let d = d.strip_prefix("https://").unwrap_or(d);
    let d = d.trim_matches('/');
    let d = d.strip_prefix("www.").unwrap_or(d).to_string();
    if d.is_empty() {
        return Err("Please enter a domain or subdomain".into());
    }
    if !d
        .chars()
        .all(|c| c.is_alphanumeric() || "-./_:\\".contains(c))
    {
        return Err("only letters, numbers, slashes, underscores and period allowed".into());
    }
    if d.contains(':') {
        return Err(
            "must not contain URI reserved characters : ? # [ ] @ ! $ & ' ( ) * + , ; =".into(),
        );
    }
    Ok(d)
}

fn valid_tz(tz: &str) -> bool {
    tz == "Etc/UTC"
        || tz == "UTC"
        || (tz.contains('/')
            && tz
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || "/_-+".contains(c)))
}

#[derive(Deserialize)]
struct CreateSite {
    domain: String,
    timezone: Option<String>,
    team: Option<String>,
}

async fn create_site(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Json(b): Json<CreateSite>,
) -> ApiResult {
    let mut errs = Errors::default();
    let domain = clean_domain(&b.domain)
        .map_err(|e| errs.add("domain", e))
        .ok();
    let tz = b.timezone.unwrap_or_else(|| "Etc/UTC".into());
    if !valid_tz(&tz) {
        errs.add("timezone", "is invalid");
    }
    if let Some(d) = &domain {
        let taken: bool = sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM sites WHERE domain = $1 OR domain_changed_from = $1)",
        )
        .bind(d)
        .fetch_one(&st.pool)
        .await?;
        if taken {
            errs.add("domain", "This domain has already been taken. Perhaps one of your team members registered it? If that's not the case, please contact support@plausible.io");
        }
    }
    errs.check()?;
    let domain = domain.unwrap();
    let team_id = match b.team.as_deref() {
        Some(ident) => {
            let (tid, role, _) = sqlx::query_as::<_, (i64, String, String)>(
                "SELECT t.id, tm.role, t.name FROM teams t JOIN team_memberships tm ON tm.team_id = t.id
                 WHERE t.identifier::text = $2 AND tm.user_id = $1",
            )
            .bind(u.user_id)
            .bind(ident)
            .fetch_optional(&st.pool)
            .await?
            .ok_or_else(ApiError::not_found)?;
            if !matches!(role.as_str(), "owner" | "admin" | "editor") {
                return Err(ApiError::forbidden());
            }
            tid
        }
        None => teams::get_or_create_team(&st.pool, u.user_id).await?,
    };
    pl_db::create_site(&st.pool, &domain, &tz, Some(team_id)).await?;
    Ok(Json(json!({ "domain": domain, "timezone": tz })))
}

// ---------- one site ----------

async fn site_json(st: &AppState, a: &SiteAccess) -> Result<Value, ApiError> {
    type Row = (
        bool,
        bool,
        Option<sqlx::types::time::Date>,
        sqlx::types::time::PrimitiveDateTime,
        bool,
        bool,
        bool,
        Option<Value>,
        Option<String>,
        sqlx::types::time::PrimitiveDateTime,
    );
    let (public, locked, stats_start, native_start, conv, funnels, props, imported_data, changed_from, inserted): Row = sqlx::query_as(
        "SELECT public, locked, stats_start_date, native_stats_start_at, conversions_enabled, funnels_enabled,
                props_enabled, imported_data, domain_changed_from, inserted_at FROM sites WHERE id = $1",
    )
    .bind(a.site.id)
    .fetch_one(&st.pool)
    .await?;
    // CE creates the tracker configuration (and its pa-<id> script) on first use.
    sqlx::query(&format!(
        "INSERT INTO tracker_script_configuration (id, site_id, inserted_at, updated_at)
         VALUES ($1, $2, {NOW}, {NOW}) ON CONFLICT (site_id) DO NOTHING"
    ))
    .bind(format!("pa-{}", teams::nanoid()))
    .bind(a.site.id)
    .execute(&st.pool)
    .await?;
    let tracker: Option<Value> = sqlx::query_scalar(
        "SELECT to_jsonb(t) - 'site_id' - 'inserted_at' - 'updated_at'
           || jsonb_build_object('script_url', $2 || '/js/' || t.id || '.js')
         FROM tracker_script_configuration t WHERE site_id = $1",
    )
    .bind(a.site.id)
    .bind(&st.web.base_url)
    .fetch_optional(&st.pool)
    .await?;
    let has_imports: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM site_imports WHERE site_id = $1 AND status = 'completed')",
    )
    .bind(a.site.id)
    .fetch_one(&st.pool)
    .await
    .unwrap_or(false);
    let team: Option<(String, String)> =
        sqlx::query_as("SELECT identifier::text, name FROM teams WHERE id = $1")
            .bind(a.team_id)
            .fetch_optional(&st.pool)
            .await?;
    Ok(json!({
        "domain": a.site.domain, "timezone": a.site.timezone, "public": public, "locked": locked,
        "role": a.role_name, "guest": a.guest,
        "team": team.map(|(i, n)| json!({"identifier": i, "name": n})),
        "stats_start_date": stats_start.map(|d| d.to_string()),
        "native_stats_start_at": iso(native_start),
        "inserted_at": iso(inserted),
        "domain_changed_from": changed_from,
        "conversions_enabled": conv, "funnels_enabled": funnels, "props_enabled": props,
        "installation": tracker.unwrap_or_else(|| json!({})),
        "has_imported_data": has_imports || imported_data.is_some(),
        "imported_data_visible": has_imports || imported_data.is_some(),
    }))
}

async fn get_site(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    Ok(Json(site_json(&st, &a).await?))
}

#[derive(Deserialize)]
struct UpdateSite {
    timezone: Option<String>,
    public: Option<bool>,
    domain: Option<String>,
    conversions_enabled: Option<bool>,
    funnels_enabled: Option<bool>,
    props_enabled: Option<bool>,
}

async fn update_site(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<UpdateSite>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let mut errs = Errors::default();
    if b.timezone.as_deref().is_some_and(|t| !valid_tz(t)) {
        errs.add("timezone", "is invalid");
    }
    let new_domain = match &b.domain {
        Some(d) if d != &a.site.domain => {
            if a.role < Role::Admin {
                return Err(ApiError::forbidden());
            }
            match clean_domain(d) {
                Ok(d) => {
                    let taken: bool = sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM sites WHERE (domain = $1 OR domain_changed_from = $1) AND id <> $2)")
                        .bind(&d)
                        .bind(a.site.id)
                        .fetch_one(&st.pool)
                        .await?;
                    if taken {
                        errs.add("domain", "This domain has already been taken.");
                    }
                    Some(d)
                }
                Err(e) => {
                    errs.add("domain", e);
                    None
                }
            }
        }
        _ => None,
    };
    errs.check()?;
    sqlx::query(
        "UPDATE sites SET timezone = COALESCE($2, timezone), public = COALESCE($3, public),
           conversions_enabled = COALESCE($4, conversions_enabled), funnels_enabled = COALESCE($5, funnels_enabled),
           props_enabled = COALESCE($6, props_enabled),
           domain_changed_from = CASE WHEN $7::text IS NULL THEN domain_changed_from ELSE domain END,
           domain_changed_at = CASE WHEN $7::text IS NULL THEN domain_changed_at ELSE now() AT TIME ZONE 'UTC' END,
           domain = COALESCE($7, domain), updated_at = now() AT TIME ZONE 'UTC' WHERE id = $1",
    )
    .bind(a.site.id)
    .bind(b.timezone)
    .bind(b.public)
    .bind(b.conversions_enabled)
    .bind(b.funnels_enabled)
    .bind(b.props_enabled)
    .bind(&new_domain)
    .execute(&st.pool)
    .await?;
    notify(&st).await;
    let a = access::require(
        &st,
        &u,
        new_domain.as_deref().unwrap_or(&domain),
        Role::Viewer,
    )
    .await?;
    Ok(Json(site_json(&st, &a).await?))
}

async fn delete_site_route(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Admin).await?;
    if a.guest {
        return Err(ApiError::forbidden());
    }
    delete_site(&st, a.site.id).await?;
    Ok(Json(json!({ "deleted": true })))
}

async fn reset_stats(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Admin).await?;
    sqlx::query(&format!("UPDATE sites SET stats_start_date = NULL, native_stats_start_at = {NOW}, imported_data = NULL WHERE id = $1"))
        .bind(a.site.id)
        .execute(&st.pool)
        .await?;
    sqlx::query("DELETE FROM site_imports WHERE site_id = $1")
        .bind(a.site.id)
        .execute(&st.pool)
        .await?;
    pl_db::jobs::enqueue(
        &st.pool,
        pl_db::jobs::Enqueue::new(
            "site_stats_removal",
            DELETE_DATA_WORKER,
            json!({ "site_id": a.site.id }),
        )
        .max_attempts(5),
    )
    .await?;
    Ok(Json(json!({ "ok": true })))
}

#[derive(Deserialize)]
struct PinBody {
    pinned: bool,
}

async fn pin_site(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<PinBody>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    if b.pinned {
        let pins: i64 = sqlx::query_scalar("SELECT count(*) FROM site_user_preferences WHERE user_id = $1 AND pinned_at IS NOT NULL")
            .bind(u.user_id)
            .fetch_one(&st.pool)
            .await?;
        if pins >= 9 {
            return Err(ApiError::new(
                StatusCode::CONFLICT,
                "You can pin at most 9 sites",
            ));
        }
    }
    let updated = sqlx::query(&format!(
        "UPDATE site_user_preferences SET pinned_at = CASE WHEN $3 THEN {NOW} END, updated_at = {NOW} WHERE user_id = $1 AND site_id = $2"
    ))
    .bind(u.user_id)
    .bind(a.site.id)
    .bind(b.pinned)
    .execute(&st.pool)
    .await?
    .rows_affected();
    if updated == 0 {
        sqlx::query(&format!(
            "INSERT INTO site_user_preferences (user_id, site_id, pinned_at, inserted_at, updated_at)
             VALUES ($1, $2, CASE WHEN $3 THEN {NOW} END, {NOW}, {NOW})"
        ))
        .bind(u.user_id)
        .bind(a.site.id)
        .bind(b.pinned)
        .execute(&st.pool)
        .await?;
    }
    Ok(Json(json!({ "pinned": b.pinned })))
}

/// Tracker script options (CE `tracker_script_configuration`).
async fn update_tracker(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<Value>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let flag = |k: &str| b.get(k).and_then(Value::as_bool);
    let install = b.get("installation_type").and_then(Value::as_str);
    if install.is_some_and(|t| !matches!(t, "manual" | "wordpress" | "gtm" | "npm")) {
        return Err(ApiError::field("installation_type", "is invalid"));
    }
    sqlx::query(&format!(
        "INSERT INTO tracker_script_configuration (id, site_id, installation_type, track_404_pages, hash_based_routing,
           outbound_links, file_downloads, revenue_tracking, tagged_events, form_submissions, pageview_props, inserted_at, updated_at)
         VALUES ($1, $2, $3, COALESCE($4, false), COALESCE($5, false), COALESCE($6, false), COALESCE($7, false),
                 COALESCE($8, false), COALESCE($9, false), COALESCE($10, false), COALESCE($11, false), {NOW}, {NOW})
         ON CONFLICT (site_id) DO UPDATE SET installation_type = COALESCE($3, tracker_script_configuration.installation_type),
           track_404_pages = COALESCE($4, tracker_script_configuration.track_404_pages),
           hash_based_routing = COALESCE($5, tracker_script_configuration.hash_based_routing),
           outbound_links = COALESCE($6, tracker_script_configuration.outbound_links),
           file_downloads = COALESCE($7, tracker_script_configuration.file_downloads),
           revenue_tracking = COALESCE($8, tracker_script_configuration.revenue_tracking),
           tagged_events = COALESCE($9, tracker_script_configuration.tagged_events),
           form_submissions = COALESCE($10, tracker_script_configuration.form_submissions),
           pageview_props = COALESCE($11, tracker_script_configuration.pageview_props), updated_at = {NOW}"
    ))
    .bind(format!("pa-{}", teams::nanoid()))
    .bind(a.site.id)
    .bind(install)
    .bind(flag("track_404_pages"))
    .bind(flag("hash_based_routing"))
    .bind(flag("outbound_links"))
    .bind(flag("file_downloads"))
    .bind(flag("revenue_tracking"))
    .bind(flag("tagged_events"))
    .bind(flag("form_submissions"))
    .bind(flag("pageview_props"))
    .execute(&st.pool)
    .await?;
    Ok(Json(site_json(&st, &a).await?))
}

// ---------- goals ----------

async fn goals_json(st: &AppState, site_id: i64) -> Result<Vec<Value>, ApiError> {
    Ok(sqlx::query_scalar(
        "SELECT jsonb_build_object('id', id, 'event_name', event_name, 'page_path', page_path, 'display_name', display_name,
           'currency', currency, 'scroll_threshold', scroll_threshold, 'custom_props', custom_props,
           'goal_type', CASE WHEN event_name IS NOT NULL THEN 'event' WHEN scroll_threshold > -1 THEN 'scroll' ELSE 'page' END)
         FROM goals WHERE site_id = $1 ORDER BY id",
    )
    .bind(site_id)
    .fetch_all(&st.pool)
    .await?)
}

async fn list_goals(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    Ok(Json(json!(goals_json(&st, a.site.id).await?)))
}

#[derive(Deserialize)]
pub(crate) struct GoalBody {
    event_name: Option<String>,
    page_path: Option<String>,
    display_name: Option<String>,
    currency: Option<String>,
    scroll_threshold: Option<i16>,
    custom_props: Option<Value>,
}

/// CE `Goal.changeset` rules: exactly one of event_name/page_path; page paths start with "/";
/// event names up to 120 chars; display name defaults to the event name or "Visit <path>";
/// scroll goals need a page path and a threshold of 1..100; revenue only for custom events.
pub(crate) fn validate_goal(
    b: &GoalBody,
) -> Result<
    (
        Option<String>,
        Option<String>,
        String,
        Option<String>,
        i16,
        Value,
    ),
    ApiError,
> {
    let mut errs = Errors::default();
    let ev = b
        .event_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let pp = b
        .page_path
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    match (&ev, &pp) {
        (None, None) => errs.add("event_name", "this field is required and cannot be blank"),
        (Some(_), Some(_)) => errs.add("event_name", "cannot co-exist with page_path"),
        _ => {}
    }
    if ev.as_deref().is_some_and(|e| e.chars().count() > 120) {
        errs.add("event_name", "should be at most 120 character(s)");
    }
    if pp.as_deref().is_some_and(|p| !p.starts_with('/')) {
        errs.add("page_path", "must start with a /");
    }
    let scroll = b.scroll_threshold.unwrap_or(-1);
    if scroll != -1 && (pp.is_none() || !(1..=100).contains(&scroll)) {
        errs.add(
            "scroll_threshold",
            "should be -1 (missing) or in range [1, 100]",
        );
    }
    let currency = b
        .currency
        .as_deref()
        .map(str::trim)
        .filter(|c| !c.is_empty())
        .map(str::to_uppercase);
    if currency.is_some() && ev.is_none() {
        errs.add("currency", "is only allowed for custom event goals");
    }
    if currency
        .as_deref()
        .is_some_and(|c| c.len() != 3 || !c.chars().all(|ch| ch.is_ascii_alphabetic()))
    {
        errs.add("currency", "is invalid");
    }
    let props = b.custom_props.clone().unwrap_or_else(|| json!({}));
    if !props.is_object()
        || props
            .as_object()
            .is_some_and(|o| o.len() > 3 || o.values().any(|v| !v.is_string()))
    {
        errs.add("custom_props", "must be a map of at most 3 string values");
    }
    let display = b
        .display_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| match (&ev, &pp) {
            (Some(e), _) => e.clone(),
            (None, Some(p)) if scroll > 0 => format!("Scroll {scroll}% on {p}"),
            (None, Some(p)) => format!("Visit {p}"),
            _ => String::new(),
        });
    if display.chars().count() > 120 {
        errs.add("display_name", "should be at most 120 character(s)");
    }
    errs.check()?;
    Ok((ev, pp, display, currency, scroll, props))
}

pub(crate) fn unique_violation(e: &sqlx::Error) -> bool {
    matches!(e, sqlx::Error::Database(d) if d.code().as_deref() == Some("23505"))
}

async fn create_goal(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<GoalBody>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let (ev, pp, display, currency, scroll, props) = validate_goal(&b)?;
    let res = sqlx::query_scalar::<_, i64>(&format!(
        "INSERT INTO goals (site_id, event_name, page_path, display_name, currency, scroll_threshold, custom_props, inserted_at, updated_at)
         VALUES ($1, $2, $3, $4, $5, $6, $7, {NOW}, {NOW}) RETURNING id"
    ))
    .bind(a.site.id)
    .bind(&ev)
    .bind(&pp)
    .bind(&display)
    .bind(&currency)
    .bind(scroll)
    .bind(&props)
    .fetch_one(&st.pool)
    .await;
    match res {
        Ok(id) => Ok(Json(json!({ "id": id }))),
        Err(e) if unique_violation(&e) => Err(ApiError::field(
            if ev.is_some() {
                "event_name"
            } else {
                "page_path"
            },
            "has already been taken",
        )),
        Err(e) => Err(e.into()),
    }
}

async fn update_goal(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, id)): Path<(String, i64)>,
    Json(b): Json<GoalBody>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let (ev, pp, display, currency, scroll, props) = validate_goal(&b)?;
    let res = sqlx::query(&format!(
        "UPDATE goals SET event_name = $3, page_path = $4, display_name = $5, currency = $6, scroll_threshold = $7,
           custom_props = $8, updated_at = {NOW} WHERE site_id = $1 AND id = $2"
    ))
    .bind(a.site.id)
    .bind(id)
    .bind(&ev)
    .bind(&pp)
    .bind(&display)
    .bind(&currency)
    .bind(scroll)
    .bind(&props)
    .execute(&st.pool)
    .await;
    match res {
        Ok(r) if r.rows_affected() == 0 => Err(ApiError::not_found()),
        Ok(_) => Ok(Json(json!({ "id": id }))),
        Err(e) if unique_violation(&e) => {
            Err(ApiError::field("display_name", "has already been taken"))
        }
        Err(e) => Err(e.into()),
    }
}

async fn delete_goal(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, id)): Path<(String, i64)>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let n = sqlx::query("DELETE FROM goals WHERE site_id = $1 AND id = $2")
        .bind(a.site.id)
        .bind(id)
        .execute(&st.pool)
        .await?
        .rows_affected();
    if n == 0 {
        return Err(ApiError::not_found());
    }
    Ok(Json(json!({ "ok": true })))
}

// ---------- funnels ----------

async fn funnel_json(st: &AppState, site_id: i64, id: i64) -> Result<Option<Value>, ApiError> {
    Ok(sqlx::query_scalar(
        "SELECT jsonb_build_object('id', f.id, 'name', f.name, 'steps',
           (SELECT jsonb_agg(jsonb_build_object('step_order', s.step_order, 'goal_id', g.id, 'display_name', g.display_name,
                                                'event_name', g.event_name, 'page_path', g.page_path) ORDER BY s.step_order)
            FROM funnel_steps s JOIN goals g ON g.id = s.goal_id WHERE s.funnel_id = f.id))
         FROM funnels f WHERE f.site_id = $1 AND f.id = $2",
    )
    .bind(site_id)
    .bind(id)
    .fetch_optional(&st.pool)
    .await?)
}

async fn list_funnels(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    let rows: Vec<Value> = sqlx::query_scalar(
        "SELECT jsonb_build_object('id', f.id, 'name', f.name, 'steps_count', (SELECT count(*) FROM funnel_steps s WHERE s.funnel_id = f.id))
         FROM funnels f WHERE f.site_id = $1 ORDER BY f.id",
    )
    .bind(a.site.id)
    .fetch_all(&st.pool)
    .await?;
    Ok(Json(json!(rows)))
}

#[derive(Deserialize)]
#[serde(untagged)]
enum Step {
    Id(i64),
    Obj { goal_id: i64 },
}

#[derive(Deserialize)]
struct FunnelIn {
    name: String,
    /// Goal ids (or {goal_id}) in step order (CE: 2 to 8 steps).
    steps: Vec<Step>,
}

struct FunnelBody {
    name: String,
    steps: Vec<i64>,
}

impl From<FunnelIn> for FunnelBody {
    fn from(f: FunnelIn) -> Self {
        Self {
            name: f.name,
            steps: f
                .steps
                .into_iter()
                .map(|s| match s {
                    Step::Id(i) | Step::Obj { goal_id: i } => i,
                })
                .collect(),
        }
    }
}

async fn save_funnel(
    st: &AppState,
    site_id: i64,
    id: Option<i64>,
    b: &FunnelBody,
) -> Result<i64, ApiError> {
    let mut errs = Errors::default();
    if b.name.trim().is_empty() {
        errs.add("name", "can't be blank");
    }
    if !(2..=8).contains(&b.steps.len()) {
        errs.add("steps", "should have at least 2 and at most 8 steps");
    }
    let owned: i64 = sqlx::query_scalar(
        "SELECT count(DISTINCT id) FROM goals WHERE site_id = $1 AND id = ANY($2)",
    )
    .bind(site_id)
    .bind(&b.steps)
    .fetch_one(&st.pool)
    .await?;
    if owned as usize != b.steps.len() {
        errs.add("steps", "must be distinct goals of this site");
    }
    errs.check()?;
    let mut tx = st.pool.begin().await?;
    let fid: i64 = match id {
        Some(id) => sqlx::query_scalar(&format!("UPDATE funnels SET name = $3, updated_at = {NOW} WHERE site_id = $1 AND id = $2 RETURNING id"))
            .bind(site_id)
            .bind(id)
            .bind(b.name.trim())
            .fetch_optional(&mut *tx)
            .await?
            .ok_or_else(ApiError::not_found)?,
        None => sqlx::query_scalar(&format!("INSERT INTO funnels (site_id, name, inserted_at, updated_at) VALUES ($1, $2, {NOW}, {NOW}) RETURNING id"))
            .bind(site_id)
            .bind(b.name.trim())
            .fetch_one(&mut *tx)
            .await
            .map_err(|e| if unique_violation(&e) { ApiError::field("name", "has already been taken") } else { e.into() })?,
    };
    sqlx::query("DELETE FROM funnel_steps WHERE funnel_id = $1")
        .bind(fid)
        .execute(&mut *tx)
        .await?;
    for (i, goal) in b.steps.iter().enumerate() {
        sqlx::query(&format!("INSERT INTO funnel_steps (funnel_id, goal_id, step_order, inserted_at, updated_at) VALUES ($1, $2, $3, {NOW}, {NOW})"))
            .bind(fid)
            .bind(goal)
            .bind(i as i32 + 1)
            .execute(&mut *tx)
            .await?;
    }
    tx.commit().await?;
    Ok(fid)
}

async fn create_funnel(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<FunnelIn>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let id = save_funnel(&st, a.site.id, None, &FunnelBody::from(b)).await?;
    Ok(Json(
        funnel_json(&st, a.site.id, id).await?.unwrap_or_default(),
    ))
}

async fn update_funnel(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, id)): Path<(String, i64)>,
    Json(b): Json<FunnelIn>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let id = save_funnel(&st, a.site.id, Some(id), &FunnelBody::from(b)).await?;
    Ok(Json(
        funnel_json(&st, a.site.id, id).await?.unwrap_or_default(),
    ))
}

/// Funnel definition; with `?period=` (and `date`, `filters`) also per-step visitors, as
/// `Plausible.Stats.Funnel.funnel/3`.
async fn get_funnel(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, id)): Path<(String, i64)>,
    axum::extract::Query(p): axum::extract::Query<std::collections::HashMap<String, String>>,
) -> Result<axum::response::Response, ApiError> {
    use axum::response::IntoResponse;
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    let mut def = funnel_json(&st, a.site.id, id)
        .await?
        .ok_or_else(ApiError::not_found)?;
    if !p.contains_key("period") {
        return Ok(Json(def).into_response());
    }
    let q = match crate::api::build_query(&st, &a.site, &p).await {
        Ok(q) => q,
        Err(r) => return Ok(r),
    };
    let goals = pl_stats::sql::load_goals(&st.pool, a.site.id).await?;
    let step_goals: Vec<pl_stats::query::Goal> = def["steps"]
        .as_array()
        .cloned()
        .unwrap_or_default()
        .iter()
        .filter_map(|s| {
            let gid = s["goal_id"].as_i64()?;
            goals.iter().find(|g| g.id == gid).cloned()
        })
        .collect();
    let counts = pl_stats::sql::funnel_steps(&st.pool, &q, &step_goals)
        .await
        .map_err(|e| ApiError::new(axum::http::StatusCode::BAD_REQUEST, e.0))?;
    let all = pl_stats::sql::aggregate(&st.pool, &q, &[pl_stats::Metric::Visitors]).await?
        ["visitors"]["value"]
        .as_i64()
        .unwrap_or(0);
    let pct = |a: i64, b: i64| {
        if b > 0 {
            ((a as f64 / b as f64) * 1000.0).round() / 10.0
        } else {
            0.0
        }
    };
    let entering = counts.first().copied().unwrap_or(0);
    let mut prev = entering;
    let steps: Vec<Value> = step_goals
        .iter()
        .zip(&counts)
        .enumerate()
        .map(|(i, (g, &v))| {
            let dropoff = if i == 0 { 0 } else { prev - v };
            let item = json!({
                "name": g.display_name,
                "label": g.display_name,
                "goal_id": g.id,
                "visitors": v,
                "conversion_rate": pct(v, entering),
                "conversion_rate_step": if i == 0 { 100.0 } else { pct(v, prev) },
                "dropoff": dropoff,
                "dropoff_percentage": if i == 0 { 0.0 } else { pct(dropoff, prev) },
            });
            prev = v;
            item
        })
        .collect();
    if let Some(o) = def.as_object_mut() {
        o.insert("steps".into(), json!(steps));
        o.insert("all_visitors".into(), json!(all));
        o.insert("entering_visitors".into(), json!(entering));
        o.insert(
            "entering_visitors_percentage".into(),
            json!(pct(entering, all)),
        );
        o.insert("never_entering_visitors".into(), json!(all - entering));
        o.insert(
            "never_entering_visitors_percentage".into(),
            json!(pct(all - entering, all)),
        );
    }
    Ok(Json(def).into_response())
}

async fn delete_funnel(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, id)): Path<(String, i64)>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let n = sqlx::query("DELETE FROM funnels WHERE site_id = $1 AND id = $2")
        .bind(a.site.id)
        .bind(id)
        .execute(&st.pool)
        .await?
        .rows_affected();
    if n == 0 {
        return Err(ApiError::not_found());
    }
    Ok(Json(json!({ "ok": true })))
}

// ---------- custom props (sites.allowed_event_props) ----------

async fn list_props(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    let props: Option<Vec<String>> =
        sqlx::query_scalar("SELECT allowed_event_props::text[] FROM sites WHERE id = $1")
            .bind(a.site.id)
            .fetch_one(&st.pool)
            .await?;
    Ok(Json(json!(props.unwrap_or_default())))
}

#[derive(Deserialize)]
struct PropBody {
    prop: String,
}

async fn add_prop(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<PropBody>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let p = b.prop.trim();
    if p.is_empty() || p.chars().count() > 300 {
        return Err(ApiError::field(
            "prop",
            "must be between 1 and 300 characters",
        ));
    }
    sqlx::query(
        "UPDATE sites SET allowed_event_props = (SELECT array_agg(DISTINCT x) FROM unnest(COALESCE(allowed_event_props, '{}') || ARRAY[$2::varchar]) x)
         WHERE id = $1",
    )
    .bind(a.site.id)
    .bind(p)
    .execute(&st.pool)
    .await?;
    list_props(State(st), CurrentUser(u), Path(domain)).await
}

async fn remove_prop(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, prop)): Path<(String, String)>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    sqlx::query("UPDATE sites SET allowed_event_props = array_remove(allowed_event_props, $2::varchar) WHERE id = $1")
        .bind(a.site.id)
        .bind(&prop)
        .execute(&st.pool)
        .await?;
    list_props(State(st), CurrentUser(u), Path(domain)).await
}

// ---------- shared links ----------

async fn list_links(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    let rows: Vec<(String, String, bool, Option<i64>)> = sqlx::query_as(
        "SELECT slug, name, password_hash IS NOT NULL, segment_id FROM shared_links WHERE site_id = $1 ORDER BY id",
    )
    .bind(a.site.id)
    .fetch_all(&st.pool)
    .await?;
    let base = &st.web.base_url;
    Ok(Json(json!(rows
        .into_iter()
        .map(|(slug, name, pw, seg)| json!({
            "slug": slug, "name": name, "password_protected": pw, "segment_id": seg,
            "url": format!("{base}/share/{}?auth={slug}", url::form_urlencoded::byte_serialize(a.site.domain.as_bytes()).collect::<String>()),
        }))
        .collect::<Vec<_>>())))
}

#[derive(Deserialize)]
struct LinkBody {
    name: String,
    password: Option<String>,
}

async fn create_link(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<LinkBody>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    if b.name.trim().is_empty() {
        return Err(ApiError::field("name", "can't be blank"));
    }
    let hash = match b.password.filter(|p| !p.is_empty()) {
        Some(p) => Some(crypto::hash_password(p).await?),
        None => None,
    };
    let slug = teams::nanoid();
    sqlx::query(&format!("INSERT INTO shared_links (site_id, slug, name, password_hash, inserted_at, updated_at) VALUES ($1, $2, $3, $4, {NOW}, {NOW})"))
        .bind(a.site.id)
        .bind(&slug)
        .bind(b.name.trim())
        .bind(hash)
        .execute(&st.pool)
        .await
        .map_err(|e| if unique_violation(&e) { ApiError::field("name", "has already been taken") } else { e.into() })?;
    Ok(Json(json!({ "slug": slug })))
}

async fn update_link(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, slug)): Path<(String, String)>,
    Json(b): Json<LinkBody>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let n = sqlx::query(&format!(
        "UPDATE shared_links SET name = $3, updated_at = {NOW} WHERE site_id = $1 AND slug = $2"
    ))
    .bind(a.site.id)
    .bind(&slug)
    .bind(b.name.trim())
    .execute(&st.pool)
    .await?
    .rows_affected();
    if n == 0 {
        return Err(ApiError::not_found());
    }
    Ok(Json(json!({ "slug": slug })))
}

async fn delete_link(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, slug)): Path<(String, String)>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let n = sqlx::query("DELETE FROM shared_links WHERE site_id = $1 AND slug = $2")
        .bind(a.site.id)
        .bind(&slug)
        .execute(&st.pool)
        .await?
        .rows_affected();
    if n == 0 {
        return Err(ApiError::not_found());
    }
    Ok(Json(json!({ "ok": true })))
}

// ---------- shields ----------

/// CE limit per site and rule type.
const SHIELD_LIMIT: i64 = 30;

fn shield_table(kind: &str) -> Result<&'static str, ApiError> {
    Ok(match kind {
        "ip" => "shield_rules_ip",
        "country" => "shield_rules_country",
        "page" => "shield_rules_page",
        "hostname" => "shield_rules_hostname",
        _ => return Err(ApiError::not_found()),
    })
}

async fn list_shields(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, kind)): Path<(String, String)>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    let t = shield_table(&kind)?;
    let rows: Vec<Value> = sqlx::query_scalar(&format!(
        "SELECT to_jsonb(r) - 'site_id' || jsonb_build_object('id', r.id::text) FROM {t} r WHERE site_id = $1 ORDER BY inserted_at"
    ))
    .bind(a.site.id)
    .fetch_all(&st.pool)
    .await?;
    Ok(Json(json!(rows)))
}

fn glob_to_regex(p: &str) -> String {
    pl_core::Glob::ce_regex_for(p)
}

async fn add_shield(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, kind)): Path<(String, String)>,
    Json(b): Json<Value>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let t = shield_table(&kind)?;
    let count: i64 = sqlx::query_scalar(&format!("SELECT count(*) FROM {t} WHERE site_id = $1"))
        .bind(a.site.id)
        .fetch_one(&st.pool)
        .await?;
    if count >= SHIELD_LIMIT {
        return Err(ApiError::new(
            StatusCode::CONFLICT,
            format!("Maximum number of rules reached ({SHIELD_LIMIT})"),
        ));
    }
    let s = |k: &str| {
        b.get(k)
            .or_else(|| b.get("value"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .map(str::to_string)
    };
    let id = uuid_v4();
    let added_by = format!("{} <{}>", u.name.clone().unwrap_or_default(), u.email);
    let res = match kind.as_str() {
        "ip" => {
            let ip = s("inet").ok_or_else(|| ApiError::field("inet", "is invalid"))?;
            if ip.parse::<std::net::IpAddr>().is_err() {
                return Err(ApiError::field("inet", "is invalid"));
            }
            sqlx::query(&format!("INSERT INTO shield_rules_ip (id, site_id, inet, description, added_by, inserted_at, updated_at) VALUES ($1::uuid, $2, $3::inet, $4, $5, {NOW}, {NOW})"))
                .bind(&id).bind(a.site.id).bind(ip).bind(s("description")).bind(&added_by)
                .execute(&st.pool).await
        }
        "country" => {
            let cc = s("country_code")
                .map(|c| c.to_uppercase())
                .filter(|c| c.len() == 2)
                .ok_or_else(|| ApiError::field("country_code", "is invalid"))?;
            sqlx::query(&format!("INSERT INTO shield_rules_country (id, site_id, country_code, added_by, inserted_at, updated_at) VALUES ($1::uuid, $2, $3, $4, {NOW}, {NOW})"))
                .bind(&id).bind(a.site.id).bind(cc).bind(&added_by)
                .execute(&st.pool).await
        }
        "page" => {
            let p = s("page_path")
                .filter(|p| p.starts_with('/'))
                .ok_or_else(|| ApiError::field("page_path", "must start with /"))?;
            sqlx::query(&format!("INSERT INTO shield_rules_page (id, site_id, page_path, page_path_pattern, added_by, inserted_at, updated_at) VALUES ($1::uuid, $2, $3, $4, $5, {NOW}, {NOW})"))
                .bind(&id).bind(a.site.id).bind(&p).bind(glob_to_regex(&p)).bind(&added_by)
                .execute(&st.pool).await
        }
        _ => {
            let h = s("hostname").ok_or_else(|| ApiError::field("hostname", "can't be blank"))?;
            sqlx::query(&format!("INSERT INTO shield_rules_hostname (id, site_id, hostname, hostname_pattern, added_by, inserted_at, updated_at) VALUES ($1::uuid, $2, $3, $4, $5, {NOW}, {NOW})"))
                .bind(&id).bind(a.site.id).bind(&h).bind(glob_to_regex(&h)).bind(&added_by)
                .execute(&st.pool).await
        }
    };
    match res {
        Ok(_) => {
            notify(&st).await;
            Ok(Json(json!({ "id": id })))
        }
        Err(e) if unique_violation(&e) => Err(ApiError::new(
            StatusCode::CONFLICT,
            "This rule already exists",
        )),
        Err(e) => Err(e.into()),
    }
}

async fn delete_shield(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, kind, id)): Path<(String, String, String)>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let t = shield_table(&kind)?;
    let n = sqlx::query(&format!(
        "DELETE FROM {t} WHERE site_id = $1 AND id::text = $2"
    ))
    .bind(a.site.id)
    .bind(&id)
    .execute(&st.pool)
    .await?
    .rows_affected();
    if n == 0 {
        return Err(ApiError::not_found());
    }
    notify(&st).await;
    Ok(Json(json!({ "ok": true })))
}

pub fn uuid_v4() -> String {
    let mut b = crypto::random_bytes::<16>();
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let h = hex::encode(b);
    format!(
        "{}-{}-{}-{}-{}",
        &h[..8],
        &h[8..12],
        &h[12..16],
        &h[16..20],
        &h[20..]
    )
}

// ---------- email reports and traffic notifications ----------

async fn get_reports(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    let weekly: Option<Vec<String>> =
        sqlx::query_scalar("SELECT recipients::text[] FROM weekly_reports WHERE site_id = $1")
            .bind(a.site.id)
            .fetch_optional(&st.pool)
            .await?;
    let monthly: Option<Vec<String>> =
        sqlx::query_scalar("SELECT recipients::text[] FROM monthly_reports WHERE site_id = $1")
            .bind(a.site.id)
            .fetch_optional(&st.pool)
            .await?;
    let notes: Vec<(String, i32, Vec<String>)> = sqlx::query_as("SELECT COALESCE(type, 'spike'), threshold, recipients::text[] FROM spike_notifications WHERE site_id = $1")
        .bind(a.site.id)
        .fetch_all(&st.pool)
        .await?;
    let note = |t: &str| {
        notes
            .iter()
            .find(|n| n.0 == t)
            .map(|n| json!({ "threshold": n.1, "recipients": n.2 }))
    };
    Ok(Json(json!({
        "weekly": weekly.map(|r| json!({ "recipients": r })),
        "monthly": monthly.map(|r| json!({ "recipients": r })),
        "spike": note("spike"),
        "drop": note("drop"),
    })))
}

/// Body: any of weekly/monthly ({recipients} or null to disable), spike/drop
/// ({threshold, recipients} or null). Omitted keys are left as they are.
async fn put_reports(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<Value>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let recips = |v: &Value| -> Result<Vec<String>, ApiError> {
        let r: Vec<String> = v
            .get("recipients")
            .and_then(Value::as_array)
            .map(|a| {
                a.iter()
                    .filter_map(|x| x.as_str().map(|s| s.trim().to_string()))
                    .collect()
            })
            .unwrap_or_default();
        if r.iter().any(|e| !crate::accounts::valid_email(e)) {
            return Err(ApiError::field("recipients", "has invalid format"));
        }
        Ok(r)
    };
    for (key, table) in [("weekly", "weekly_reports"), ("monthly", "monthly_reports")] {
        match b.get(key) {
            None => {}
            Some(Value::Null) => {
                sqlx::query(&format!("DELETE FROM {table} WHERE site_id = $1"))
                    .bind(a.site.id)
                    .execute(&st.pool)
                    .await?;
            }
            Some(v) => {
                let r = recips(v)?;
                let n = sqlx::query(&format!("UPDATE {table} SET recipients = $2::citext[], updated_at = {NOW} WHERE site_id = $1"))
                    .bind(a.site.id).bind(&r).execute(&st.pool).await?.rows_affected();
                if n == 0 {
                    sqlx::query(&format!("INSERT INTO {table} (site_id, recipients, inserted_at, updated_at) VALUES ($1, $2::citext[], {NOW}, {NOW})"))
                        .bind(a.site.id).bind(&r).execute(&st.pool).await?;
                }
            }
        }
    }
    for key in ["spike", "drop"] {
        match b.get(key) {
            None => {}
            Some(Value::Null) => {
                sqlx::query("DELETE FROM spike_notifications WHERE site_id = $1 AND COALESCE(type, 'spike') = $2").bind(a.site.id).bind(key).execute(&st.pool).await?;
            }
            Some(v) => {
                let r = recips(v)?;
                let threshold = v.get("threshold").and_then(Value::as_i64).unwrap_or(10) as i32;
                if threshold < 1 {
                    return Err(ApiError::field("threshold", "must be greater than 0"));
                }
                let n = sqlx::query(&format!("UPDATE spike_notifications SET recipients = $3::citext[], threshold = $4, updated_at = {NOW} WHERE site_id = $1 AND COALESCE(type, 'spike') = $2"))
                    .bind(a.site.id).bind(key).bind(&r).bind(threshold).execute(&st.pool).await?.rows_affected();
                if n == 0 {
                    sqlx::query(&format!("INSERT INTO spike_notifications (site_id, type, recipients, threshold, inserted_at, updated_at) VALUES ($1, $2, $3::citext[], $4, {NOW}, {NOW})"))
                        .bind(a.site.id).bind(key).bind(&r).bind(threshold).execute(&st.pool).await?;
                }
            }
        }
    }
    get_reports(State(st), CurrentUser(u), Path(domain)).await
}

// ---------- plugin tokens (CE Plugins API) ----------

async fn list_tokens(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let rows: Vec<Value> = sqlx::query_scalar(
        "SELECT jsonb_build_object('id', id::text, 'hint', hint, 'description', description, 'last_used_at', last_used_at, 'inserted_at', inserted_at)
         FROM plugins_api_tokens WHERE site_id = $1 ORDER BY inserted_at",
    )
    .bind(a.site.id)
    .fetch_all(&st.pool)
    .await?;
    Ok(Json(json!(rows)))
}

#[derive(Deserialize)]
struct TokenBody {
    description: String,
}

/// CE `Plugins.API.Token`: random raw token shown once, stored as sha256, hint = last 4 chars.
async fn create_token(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<TokenBody>,
) -> ApiResult {
    use sha2::Digest;
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    // CE Token.generate: "plausible-plugin-selfhost-" + base64 of 30 random bytes.
    let raw = format!(
        "plausible-plugin-selfhost-{}",
        base64::Engine::encode(
            &base64::engine::general_purpose::STANDARD,
            crypto::random_bytes::<30>()
        )
    );
    let hash = sha2::Sha256::digest(raw.as_bytes()).to_vec();
    let hint = raw[raw.len() - 4..].to_string();
    sqlx::query(&format!("INSERT INTO plugins_api_tokens (id, site_id, token_hash, hint, description, inserted_at, updated_at) VALUES ($1::uuid, $2, $3, $4, $5, {NOW}, {NOW})"))
        .bind(uuid_v4())
        .bind(a.site.id)
        .bind(hash)
        .bind(&hint)
        .bind(b.description.trim())
        .execute(&st.pool)
        .await?;
    Ok(Json(json!({ "token": raw, "hint": hint })))
}

async fn delete_token(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, id)): Path<(String, String)>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let n = sqlx::query("DELETE FROM plugins_api_tokens WHERE site_id = $1 AND id::text = $2")
        .bind(a.site.id)
        .bind(&id)
        .execute(&st.pool)
        .await?
        .rows_affected();
    if n == 0 {
        return Err(ApiError::not_found());
    }
    Ok(Json(json!({ "ok": true })))
}

/// Google Search Console: needs GOOGLE_CLIENT_ID/SECRET; the OAuth flow lives with the
/// Google import code. Until connected this reports the state CE shows.
async fn gsc_status(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    let row: Option<(Option<String>, String)> =
        sqlx::query_as("SELECT property, email::text FROM google_auth WHERE site_id = $1")
            .bind(a.site.id)
            .fetch_optional(&st.pool)
            .await
            .unwrap_or(None);
    // NOT YET PORTED: the GSC OAuth flow (and Search Terms) lands with stats parity; until
    // then the UI keeps the connect button disabled.
    let configured = false;
    Ok(Json(json!({
        "configured": configured,
        "connected": row.is_some(),
        "property": row.as_ref().and_then(|r| r.0.clone()),
        "email": row.map(|r| r.1),
    })))
}
