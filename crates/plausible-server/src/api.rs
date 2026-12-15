//! HTTP routes. Paths, status codes and bodies follow upstream CE.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;

use axum::body::Bytes;
use axum::extract::{ConnectInfo, DefaultBodyLimit, Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use pl_ingest::{parse_request, Ingestor};
use pl_stats::period;
use pl_stats::query::{parse_filters, Metric};
use pl_stats::sql::{self, Interval};
use serde_json::json;

use crate::{auth, remote_ip};

#[derive(Clone)]
pub struct AppState {
    pub pool: pl_db::sqlx::PgPool,
    pub ingestor: Arc<Ingestor>,
    pub stats_cache: Arc<crate::stats_cache::StatsCache>,
    pub secret_key_base: String,
    /// Read the visitor country from `CDN-RequestCountryCode` (bunny.net) or `CF-IPCountry`.
    pub trust_cdn_country: bool,
    pub web: crate::web::Shared,
    pub statics: Arc<crate::static_files::StaticConfig>,
}

pub fn router(state: AppState) -> Router {
    Router::new()
        .route(
            "/api/event",
            post(event).layer(DefaultBodyLimit::max(1_000_000)),
        )
        .route("/api/health", get(ready))
        .route("/api/system/health/live", get(live))
        .route("/api/system/health/ready", get(ready))
        .route("/_internal/clear-cache", post(clear_cache))
        .route("/api/v1/stats/aggregate", get(aggregate))
        .route("/api/v1/stats/timeseries", get(timeseries))
        .route("/api/v1/stats/breakdown", get(breakdown))
        .route("/api/v1/stats/realtime/visitors", get(realtime))
        .route("/api/v2/query", post(crate::query_v2::query))
        .route("/api/docs/query/schema.json", get(crate::query_v2::schema))
        .route(
            "/api/stats/{domain}/suggestions/{filter_name}",
            get(filter_suggestions),
        )
        .route(
            "/api/stats/{domain}/suggestions/custom-prop-values/{prop_key}",
            get(custom_prop_value_suggestions),
        )
        .merge(crate::ce_stats::routes())
        .merge(crate::accounts::routes())
        .merge(crate::teams::routes())
        .merge(crate::sites::routes())
        .merge(crate::share::routes())
        .merge(crate::io_routes::routes())
        .merge(crate::segments::routes())
        .merge(crate::gsc::routes())
        .merge(crate::plugins_api::routes())
        .merge(crate::favicon::routes())
        .route("/js/{file}", get(crate::static_files::tracker))
        .route("/{domain}/export", get(crate::csv_export::export))
        .route(
            "/sites/{domain}/{kind}/unsubscribe",
            get(crate::reports::unsubscribe),
        )
        .fallback(crate::static_files::ui)
        .with_state(state)
}

async fn event(
    State(st): State<AppState>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    body: Bytes,
) -> Response {
    let req = match parse_request(&body) {
        Ok(r) => r,
        Err(errs) => return (StatusCode::BAD_REQUEST, Json(errs)).into_response(),
    };
    let ua = headers
        .get(header::USER_AGENT)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    let ip = remote_ip::get(&headers, peer);
    let country = st
        .trust_cdn_country
        .then(|| {
            ["cdn-requestcountrycode", "cf-ipcountry"]
                .iter()
                .find_map(|h| headers.get(*h).and_then(|v| v.to_str().ok()))
        })
        .flatten();
    // Set by a CDN or proxy in front of the server, as CE reads it.
    let ip_type = headers
        .get("x-plausible-ip-type")
        .and_then(|v| v.to_str().ok());
    let outcome = st.ingestor.ingest(&req, ua, &ip, country, ip_type);
    let mut resp = (StatusCode::ACCEPTED, "ok").into_response();
    if !outcome.dropped.is_empty() {
        resp.headers_mut()
            .insert("x-plausible-dropped", outcome.dropped.len().into());
    }
    resp
}

async fn live() -> impl IntoResponse {
    Json(json!({ "status": "ok" }))
}

async fn clear_cache(
    State(st): State<AppState>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
) -> Response {
    if !peer.ip().is_loopback() {
        return StatusCode::FORBIDDEN.into_response();
    }
    st.stats_cache.clear();
    StatusCode::NO_CONTENT.into_response()
}

async fn ready(State(st): State<AppState>) -> Response {
    match pl_db::sqlx::query("SELECT 1").execute(&st.pool).await {
        Ok(_) => Json(json!({ "postgres": "ok" })).into_response(),
        Err(_) => (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(json!({ "postgres": "error" })),
        )
            .into_response(),
    }
}

fn err(status: StatusCode, msg: impl Into<String>) -> Response {
    (status, Json(json!({ "error": msg.into() }))).into_response()
}

type Params = HashMap<String, String>;

/// Bearer-key check plus site lookup, as `PlausibleWeb.Plugs.AuthorizePublicAPI`.
pub(crate) async fn authorize(
    st: &AppState,
    headers: &HeaderMap,
    p: &Params,
) -> Result<pl_core::Site, Response> {
    let key = headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .map(str::trim)
        .filter(|k| !k.is_empty());
    let Some(key) = key else {
        // Dashboard use (web UI): member session, shared link or public site.
        let missing = || {
            err(
                StatusCode::UNAUTHORIZED,
                "Missing API key. Please use a valid Plausible API key as a Bearer Token.",
            )
        };
        let domain = p.get("site_id").ok_or_else(missing)?;
        let site = st
            .ingestor
            .sites
            .read()
            .unwrap()
            .get(domain.as_str())
            .cloned();
        let Some(site) = site else {
            return Err(missing());
        };
        return match crate::share::dashboard_access(
            st,
            headers,
            site.id,
            &site.domain,
            p.get("auth").map(String::as_str),
        )
        .await
        {
            Ok(true) => Ok(site),
            Ok(false) => Err(missing()),
            Err(e) => Err(e.into_response()),
        };
    };
    let invalid = || {
        err(StatusCode::UNAUTHORIZED, "Invalid API key or site ID. Please make sure you're using a valid API key with access to the site you've requested.")
    };
    let domain = p.get("site_id").ok_or_else(|| {
        err(
            StatusCode::BAD_REQUEST,
            "Missing site ID. Please provide the required site_id parameter with your request.",
        )
    })?;
    let site = st
        .ingestor
        .sites
        .read()
        .unwrap()
        .get(domain.as_str())
        .cloned();
    let Some(site) = site else {
        // CE answers the same for an unknown site as for a key without access.
        return match auth::check_key_for_site(&st.pool, &st.secret_key_base, key, -1).await {
            Ok(_) => Err(invalid()),
            Err(e) => Err(err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string())),
        };
    };
    match auth::check_key_for_site(&st.pool, &st.secret_key_base, key, site.id).await {
        Ok(auth::KeyCheck::Ok) => Ok(site),
        Ok(_) => Err(invalid()),
        Err(e) => Err(err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string())),
    }
}

/// The site's first day of stats, for `period=all` (`Site.stats_start_date`).
pub(crate) async fn stats_start(st: &AppState, site_id: i64, tz: &str) -> Option<time::Date> {
    pl_db::sqlx::query_scalar(
        "SELECT coalesce(stats_start_date, (native_stats_start_at AT TIME ZONE 'UTC' AT TIME ZONE $2)::date,
                         (inserted_at AT TIME ZONE 'UTC' AT TIME ZONE $2)::date)
         FROM sites WHERE id = $1",
    )
    .bind(site_id)
    .bind(tz)
    .fetch_optional(&st.pool)
    .await
    .ok()
    .flatten()
}

pub(crate) async fn build_query(
    st: &AppState,
    site: &pl_core::Site,
    p: &Params,
) -> Result<pl_stats::Query, Response> {
    let today = sql::today_in(&st.pool, &site.timezone)
        .await
        .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
    let period = p.get("period").map(String::as_str).unwrap_or("30d");
    let mut realtime_minutes = None;
    let range = match period {
        "realtime" | "30m" => {
            realtime_minutes = Some(30);
            period::DateRange {
                from: today,
                to: today,
            }
        }
        "all" => {
            let from = stats_start(st, site.id, &site.timezone)
                .await
                .unwrap_or(today)
                .min(today);
            period::DateRange { from, to: today }
        }
        _ => period::resolve(period, p.get("date").map(String::as_str), today)
            .map_err(|e| err(StatusCode::BAD_REQUEST, e.0))?,
    };
    // `segment==1|2` (dashboard segment filter) is expanded from the saved segment's filters.
    let raw_filters = p.get("filters").map(String::as_str).unwrap_or("");
    let (seg_parts, rest): (Vec<&str>, Vec<&str>) = raw_filters
        .split(';')
        .filter(|x| !x.trim().is_empty())
        .partition(|x| x.trim_start().starts_with("segment=="));
    let mut filters =
        parse_filters(&rest.join(";")).map_err(|e| err(StatusCode::BAD_REQUEST, e.0))?;
    if !seg_parts.is_empty() {
        let ids: Vec<i64> = seg_parts
            .iter()
            .flat_map(|x| x.trim()["segment==".len()..].split('|'))
            .filter_map(|x| x.trim().parse().ok())
            .collect();
        let goals = sql::load_goals(&st.pool, site.id)
            .await
            .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?;
        filters.extend(
            crate::query_v2::segment_filters(&st.pool, site.id, &ids, &goals)
                .await
                .map_err(|e| err(StatusCode::BAD_REQUEST, e))?,
        );
    }
    let wants_goals = filters
        .iter()
        .flat_map(|f| f.leaves(true))
        .any(|f| f.column == pl_stats::query::Column::Goal)
        || p.get("property").is_some_and(|x| x == "event:goal");
    let goals = if wants_goals {
        sql::load_goals(&st.pool, site.id)
            .await
            .map_err(|e| err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()))?
    } else {
        vec![]
    };
    Ok(pl_stats::Query {
        site_id: site.id,
        timezone: site.timezone.clone(),
        range,
        include_imported: realtime_minutes.is_none()
            && p.get("with_imported").is_some_and(|x| x == "true"),
        realtime_minutes,
        filters,
        goals,
        utc_bounds: None,
    })
}

fn metrics(p: &Params) -> Result<Vec<Metric>, Response> {
    p.get("metrics")
        .map(String::as_str)
        .unwrap_or("visitors")
        .split(',')
        .map(|m| Metric::parse(m.trim()).map_err(|e| err(StatusCode::BAD_REQUEST, e.0)))
        .collect()
}

async fn aggregate(
    State(st): State<AppState>,
    headers: HeaderMap,
    Query(p): Query<Params>,
) -> Response {
    let site = match authorize(&st, &headers, &p).await {
        Ok(s) => s,
        Err(r) => return r,
    };
    let (q, m) = match (build_query(&st, &site, &p).await, metrics(&p)) {
        (Ok(q), Ok(m)) => (q, m),
        (Err(r), _) | (_, Err(r)) => return r,
    };
    // v1: `compare=previous_period`. Dashboard (CE's internal API names): `comparison=
    // previous_period|year_over_year|custom` with `compare_from`/`compare_to` and
    // `match_day_of_week=true`; the response then names the comparison dates.
    let mode = match (
        p.get("compare").map(String::as_str),
        p.get("comparison").map(String::as_str),
    ) {
        (None | Some(""), None | Some("") | Some("off")) => None,
        (Some("previous_period"), _) | (_, Some("previous_period")) => {
            Some(sql::CompareMode::PreviousPeriod)
        }
        (None | Some(""), Some("year_over_year")) => Some(sql::CompareMode::YearOverYear),
        (None | Some(""), Some("custom")) => {
            let d = |k: &str| {
                p.get(k).and_then(|v| {
                    time::Date::parse(v, time::macros::format_description!("[year]-[month]-[day]"))
                        .ok()
                })
            };
            match (d("compare_from"), d("compare_to")) {
                (Some(from), Some(to)) if from <= to => {
                    Some(sql::CompareMode::Custom(period::DateRange { from, to }))
                }
                _ => return err(
                    StatusCode::BAD_REQUEST,
                    "Invalid compare_from/compare_to: expected two dates (YYYY-MM-DD), from <= to.",
                ),
            }
        }
        (Some(other), _) | (None, Some(other)) => {
            return err(
                StatusCode::BAD_REQUEST,
                format!("Error parsing `compare` parameter: invalid value `{other}`"),
            )
        }
    };
    let compare = match mode {
        Some(mode) if q.realtime_minutes.is_none() => {
            let today = sql::today_in(&st.pool, &site.timezone)
                .await
                .unwrap_or(q.range.to);
            let mut cq = q.clone();
            cq.range = sql::comparison_range(
                q.range,
                today,
                mode,
                p.get("match_day_of_week").is_some_and(|v| v == "true"),
            );
            Some(cq)
        }
        _ => None,
    };
    let dashboard = p
        .get("comparison")
        .is_some_and(|c| !c.is_empty() && c != "off");
    match sql::aggregate_compare(&st.pool, &q, &m, compare.as_ref()).await {
        Ok(results) => match compare.filter(|_| dashboard) {
            Some(cq) => Json(json!({
                "results": results,
                "comparison": {"from": cq.range.from.to_string(), "to": cq.range.to.to_string()},
            }))
            .into_response(),
            None => Json(json!({ "results": results })).into_response(),
        },
        Err(e) => err(StatusCode::BAD_REQUEST, e.0),
    }
}

async fn timeseries(
    State(st): State<AppState>,
    headers: HeaderMap,
    Query(p): Query<Params>,
) -> Response {
    let site = match authorize(&st, &headers, &p).await {
        Ok(s) => s,
        Err(r) => return r,
    };
    let (q, m) = match (build_query(&st, &site, &p).await, metrics(&p)) {
        (Ok(q), Ok(m)) => (q, m),
        (Err(r), _) | (_, Err(r)) => return r,
    };
    let default_interval = match p.get("period").map(String::as_str) {
        Some("realtime" | "30m") => "minute",
        Some("day") => "hour",
        Some("6mo" | "12mo" | "year") => "month",
        _ => "date",
    };
    let raw = p
        .get("interval")
        .map(String::as_str)
        .filter(|s| !s.is_empty())
        .unwrap_or(default_interval);
    let Some(interval) = Interval::parse(raw) else {
        return err(StatusCode::BAD_REQUEST, format!("Error parsing `interval` parameter: invalid interval `{raw}`. Valid intervals are `minute`, `hour`, `date`, `week`, `month`"));
    };
    // CE's `imports_warning`: imported data is stored per day, so hour/minute graphs leave it
    // out (`:unsupported_interval`) while the top stats still count it. Only said when a
    // completed import actually covers the period, so the dashboard can explain the gap.
    let mut warning = None;
    if q.include_imported && matches!(interval, Interval::Hour | Interval::Minute) {
        let in_range: bool = pl_db::sqlx::query_scalar(
            "SELECT EXISTS (SELECT 1 FROM site_imports WHERE site_id = $1 AND status = 'completed'
                    AND start_date <= $3 AND end_date >= $2)",
        )
        .bind(q.site_id)
        .bind(q.range.from)
        .bind(q.range.to)
        .fetch_one(&st.pool)
        .await
        .unwrap_or_else(|e| {
            tracing::warn!(error = %e, "imports range check failed");
            false
        });
        if in_range {
            warning = Some("Imported stats are not included because the time dimension (i.e. the interval) is too short.");
        }
    }
    match sql::timeseries(&st.pool, &q, &m, interval).await {
        Ok(results) => match warning {
            Some(w) => Json(json!({ "results": results, "warning": w })).into_response(),
            None => Json(json!({ "results": results })).into_response(),
        },
        Err(e) => err(StatusCode::BAD_REQUEST, e.0),
    }
}

async fn breakdown(
    State(st): State<AppState>,
    headers: HeaderMap,
    Query(p): Query<Params>,
) -> Response {
    let site = match authorize(&st, &headers, &p).await {
        Ok(s) => s,
        Err(r) => return r,
    };
    let Some(prop) = p.get("property") else {
        return err(StatusCode::BAD_REQUEST, "The `property` parameter is required. Please provide at least one property to show a breakdown by.");
    };
    let (q, m) = match (build_query(&st, &site, &p).await, metrics(&p)) {
        (Ok(q), Ok(m)) => (q, m),
        (Err(r), _) | (_, Err(r)) => return r,
    };
    let limit = match p.get("limit").map(|l| l.parse::<i64>()) {
        None => 100,
        Some(Ok(l)) if (1..=1000).contains(&l) => l,
        _ => {
            return err(
                StatusCode::BAD_REQUEST,
                "Please provide limit as a number between 1 and 1000.",
            )
        }
    };
    let page = match p.get("page").map(|l| l.parse::<i64>()) {
        None => 1,
        Some(Ok(n)) if n > 0 => n,
        _ => {
            return err(
                StatusCode::BAD_REQUEST,
                "Please provide page as a number greater than 0.",
            )
        }
    };
    match sql::breakdown(&st.pool, &q, prop, &m, limit, page).await {
        Ok(mut results) => {
            crate::geo_names::label(&st.pool, prop, &mut results).await;
            Json(json!({ "results": results })).into_response()
        }
        Err(e) => err(StatusCode::BAD_REQUEST, e.0),
    }
}

async fn realtime(
    State(st): State<AppState>,
    headers: HeaderMap,
    Query(p): Query<Params>,
) -> Response {
    let site = match authorize(&st, &headers, &p).await {
        Ok(s) => s,
        Err(r) => return r,
    };
    match sql::current_visitors(&st.pool, site.id).await {
        Ok(n) => Json(json!(n)).into_response(),
        Err(e) => err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()),
    }
}

/// Site, query and search term for the suggestion endpoints.
pub(crate) async fn suggestion_query(
    st: &AppState,
    headers: &HeaderMap,
    domain: String,
    mut p: Params,
) -> Result<(pl_core::Site, pl_stats::Query, Params), Response> {
    p.insert("site_id".into(), domain);
    let site = authorize(st, headers, &p).await?;
    let q = build_query(st, &site, &p).await?;
    Ok((site, q, p))
}

/// `GET /api/stats/:domain/suggestions/:filter_name?q=` (`StatsController.filter_suggestions`).
async fn filter_suggestions(
    State(st): State<AppState>,
    headers: HeaderMap,
    axum::extract::Path((domain, filter)): axum::extract::Path<(String, String)>,
    Query(p): Query<Params>,
) -> Response {
    let (site, q, p) = match suggestion_query(&st, &headers, domain, p).await {
        Ok(x) => x,
        Err(r) => return r,
    };
    // CE answers 400 without `q`; prop_key tolerates it, as our UI lists keys without one.
    let search = match p.get("q") {
        Some(q) => q.clone(),
        None if filter == "prop_key" => String::new(),
        None => return err(StatusCode::BAD_REQUEST, "Search parameter 'q' is required"),
    };
    let wrap = |vals: Vec<String>| {
        let mut seen = std::collections::HashSet::new();
        Json(json!(vals
            .into_iter()
            .filter(|v| seen.insert(v.clone()))
            .map(|k| json!({ "value": k, "label": k }))
            .collect::<Vec<_>>()))
        .into_response()
    };
    match filter.as_str() {
        "prop_key" => {
            let like = format!("%{}%", search.replace(['%', '_'], ""));
            match sql::prop_key_suggestions(&st.pool, &q, &like).await {
                Ok(keys) => wrap(keys),
                Err(e) => err(StatusCode::BAD_REQUEST, e.0),
            }
        }
        "goal" => match sql::load_goals(&st.pool, site.id).await {
            Ok(goals) => wrap(
                goals
                    .into_iter()
                    .map(|g| g.display_name)
                    .filter(|n| n.to_lowercase().contains(&search.to_lowercase()))
                    .collect(),
            ),
            Err(e) => err(StatusCode::INTERNAL_SERVER_ERROR, e.to_string()),
        },
        f => match sql::filter_suggestions(&st.pool, &q, f, &search).await {
            Ok(v) => Json(v).into_response(),
            Err(e) => err(StatusCode::BAD_REQUEST, e.0),
        },
    }
}

/// `GET /api/stats/:domain/suggestions/custom-prop-values/:prop_key?q=`.
async fn custom_prop_value_suggestions(
    State(st): State<AppState>,
    headers: HeaderMap,
    axum::extract::Path((domain, key)): axum::extract::Path<(String, String)>,
    Query(p): Query<Params>,
) -> Response {
    let (_, q, p) = match suggestion_query(&st, &headers, domain, p).await {
        Ok(x) => x,
        Err(r) => return r,
    };
    let search = p.get("q").cloned().unwrap_or_default();
    match sql::custom_prop_value_suggestions(&st.pool, &q, &key, &search).await {
        Ok(v) => Json(v).into_response(),
        Err(e) => err(StatusCode::BAD_REQUEST, e.0),
    }
}
