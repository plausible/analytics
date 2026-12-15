//! Plausible CE internal dashboard API (`/api/stats/{domain}/*`).
//!
//! Powers the dashboard panels, `.github/compose-test.sh`, and `bench/run.sh`:
//! `top-stats`, `main-graph`, `current-visitors`, `sources`, `channels`, `utm_*`,
//! `referrers/{source}`, `pages`, `entry-pages`, `exit-pages`, `countries`, `regions`,
//! `cities`, `browsers`, `browser-versions`, `operating-systems`, `operating-system-versions`,
//! `screen-sizes`, `conversions`, `custom-prop-values/{prop_key}`, and `funnels/{id}`.
//!
//! Uses `StatsCache` for single-flight coalescing, SWR caching, and shared `total_visitors`
//! across all panels of a dashboard load (eliminating 12 redundant full-range visitor scans!).

use std::collections::HashMap;
use std::sync::Arc;

use axum::body::Bytes;
use axum::extract::{Path, Query as AxumQuery, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use pl_stats::period::{self, DateRange};
use pl_stats::query::{Metric, Query};
use pl_stats::sql::{self, Interval};
use serde_json::{json, Value};

use crate::api::{authorize, stats_start, AppState};
use crate::{geo_names, query_v2};

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/stats/{domain}/top-stats", get(top_stats))
        .route("/api/stats/{domain}/main-graph", get(main_graph))
        .route("/api/stats/{domain}/current-visitors", get(current_visitors))
        .route("/api/stats/{domain}/sources", get(sources))
        .route("/api/stats/{domain}/channels", get(channels))
        .route("/api/stats/{domain}/utm_mediums", get(utm_mediums))
        .route("/api/stats/{domain}/utm_sources", get(utm_sources))
        .route("/api/stats/{domain}/utm_campaigns", get(utm_campaigns))
        .route("/api/stats/{domain}/utm_contents", get(utm_contents))
        .route("/api/stats/{domain}/utm_terms", get(utm_terms))
        .route("/api/stats/{domain}/referrers/{source}", get(referrers))
        .route("/api/stats/{domain}/pages", get(pages))
        .route("/api/stats/{domain}/entry-pages", get(entry_pages))
        .route("/api/stats/{domain}/exit-pages", get(exit_pages))
        .route("/api/stats/{domain}/countries", get(countries))
        .route("/api/stats/{domain}/regions", get(regions))
        .route("/api/stats/{domain}/cities", get(cities))
        .route("/api/stats/{domain}/browsers", get(browsers))
        .route("/api/stats/{domain}/browser-versions", get(browser_versions))
        .route("/api/stats/{domain}/operating-systems", get(operating_systems))
        .route(
            "/api/stats/{domain}/operating-system-versions",
            get(operating_system_versions),
        )
        .route("/api/stats/{domain}/screen-sizes", get(screen_sizes))
        .route("/api/stats/{domain}/conversions", get(conversions))
        .route(
            "/api/stats/{domain}/custom-prop-values/{prop_key}",
            get(custom_prop_values),
        )
        .route("/api/stats/{domain}/funnels/{id}", get(funnel))
}

fn json_bytes_resp(bytes: Bytes) -> Response {
    (
        StatusCode::OK,
        [(header::CONTENT_TYPE, "application/json")],
        bytes,
    )
        .into_response()
}

fn bad_req(msg: impl Into<String>) -> Response {
    (
        StatusCode::BAD_REQUEST,
        Json(json!({ "error": msg.into() })),
    )
        .into_response()
}

fn parse_pagination(p: &HashMap<String, String>) -> (i64, i64) {
    let limit = p
        .get("limit")
        .and_then(|s| s.parse::<i64>().ok())
        .unwrap_or(9)
        .clamp(1, 1000);
    let page = p
        .get("page")
        .and_then(|s| s.parse::<i64>().ok())
        .unwrap_or(1)
        .max(1);
    (limit, page)
}

async fn load_site_segments(pool: &pl_db::sqlx::PgPool, site_id: i64) -> HashMap<i64, Value> {
    let rows: Vec<(i64, Value)> = pl_db::sqlx::query_as(
        "SELECT id, segment_data FROM segments WHERE site_id = $1 AND type = 'site'",
    )
    .bind(site_id)
    .fetch_all(pool)
    .await
    .unwrap_or_default();
    rows.into_iter()
        .filter_map(|(id, d)| d.get("filters").cloned().map(|f| (id, f)))
        .collect()
}

/// Resolves a dashboard request into `(Query, today, includes_today, allow_stale, base_cache_key)`.
async fn build_dashboard_query(
    st: &AppState,
    headers: &HeaderMap,
    domain: &str,
    mut p: HashMap<String, String>,
    need_goals: bool,
) -> Result<(pl_core::Site, Query, time::Date, bool, bool, String), Response> {
    p.insert("site_id".into(), domain.to_string());
    let site = authorize(st, headers, &p).await?;
    let today = sql::today_in(&st.pool, &site.timezone)
        .await
        .map_err(|e| bad_req(e.to_string()))?;

    let period_raw = p.get("period").map(String::as_str).unwrap_or("30d");
    let date_param = p
        .get("date")
        .map(String::as_str)
        .or_else(|| {
            if period_raw == "custom" {
                None
            } else {
                None
            }
        });
    let custom_dates = if period_raw == "custom" {
        match (p.get("from"), p.get("to")) {
            (Some(f), Some(t)) => Some(format!("{f},{t}")),
            _ => p.get("date").cloned(),
        }
    } else {
        date_param.map(String::from)
    };

    let (range, realtime_minutes) = if period_raw == "realtime" {
        (DateRange { from: today, to: today }, Some(30))
    } else if period_raw == "all" {
        let from = stats_start(st, site.id, &site.timezone)
            .await
            .unwrap_or(today)
            .min(today);
        (DateRange { from, to: today }, None)
    } else {
        let r = period::resolve(period_raw, custom_dates.as_deref(), today)
            .map_err(|e| bad_req(e.0))?;
        (r, None)
    };

    let raw_filters = p.get("filters").map(String::as_str).unwrap_or("");
    let goals = if need_goals || raw_filters.contains("event:goal") {
        sql::load_goals(&st.pool, site.id).await.unwrap_or_default()
    } else {
        vec![]
    };
    let segments = if raw_filters.contains("segment") {
        load_site_segments(&st.pool, site.id).await
    } else {
        HashMap::new()
    };
    let filters = if raw_filters.is_empty() {
        vec![]
    } else {
        query_v2::parse_dashboard_filters(&goals, &segments, raw_filters).map_err(bad_req)?
    };

    let include_imported = matches!(
        p.get("with_imported").map(String::as_str),
        Some("true" | "1")
    );
    let q = Query {
        site_id: site.id,
        timezone: site.timezone.clone(),
        range,
        realtime_minutes,
        utc_bounds: None,
        filters,
        goals,
        include_imported,
    };

    let includes_today = realtime_minutes.is_some() || range.to >= today;
    let allow_stale = realtime_minutes.is_none() && (range.to - range.from).whole_days() >= 1;
    let base_key = format!(
        "s={}:r={}..{}:rt={:?}:imp={}:f={}",
        site.id, range.from, range.to, realtime_minutes, include_imported, raw_filters
    );

    Ok((site, q, today, includes_today, allow_stale, base_key))
}

async fn get_shared_total_visitors(
    st: &AppState,
    q: &Query,
    includes_today: bool,
    allow_stale: bool,
    base_key: &str,
) -> Result<i64, String> {
    let key = format!("tot_v:{base_key}");
    let pool = st.pool.clone();
    let q_owned = q.clone();
    st.stats_cache
        .shared_total_visitors(key, includes_today, allow_stale, move || async move {
            let v = sql::aggregate(&pool, &q_owned, &[Metric::Visitors])
                .await
                .map_err(|e| e.to_string())?;
            Ok(v.get("visitors")
                .and_then(|o| o.get("value"))
                .and_then(Value::as_i64)
                .unwrap_or(0))
        })
        .await
}

/// `GET /api/stats/{domain}/top-stats`
async fn top_stats(
    State(st): State<AppState>,
    headers: HeaderMap,
    Path(domain): Path<String>,
    AxumQuery(p): AxumQuery<HashMap<String, String>>,
) -> Response {
    let period_raw = p.get("period").cloned().unwrap_or_else(|| "30d".into());
    let interval = p
        .get("interval")
        .cloned()
        .unwrap_or_else(|| default_interval(&period_raw).to_string());
    let (_, q, _, includes_today, allow_stale, base_key) =
        match build_dashboard_query(&st, &headers, &domain, p, false).await {
            Ok(v) => v,
            Err(r) => return r,
        };
    let key = format!("top:{base_key}:iv={interval}");
    let pool = st.pool.clone();
    let cache = Arc::clone(&st.stats_cache);
    let tot_key = format!("tot_v:{base_key}");
    let from = q.range.from.to_string();
    let to = q.range.to.to_string();
    let inc_imp = q.include_imported;
    let res = st
        .stats_cache
        .get_or_compute(key, includes_today, allow_stale, move || async move {
            let metrics = [
                Metric::Visitors,
                Metric::Visits,
                Metric::Pageviews,
                Metric::ViewsPerVisit,
                Metric::BounceRate,
                Metric::VisitDuration,
            ];
            let agg = sql::aggregate(&pool, &q, &metrics)
                .await
                .map_err(|e| e.to_string())?;
            let val = |k: &str| {
                agg.get(k)
                    .and_then(|o| o.get("value"))
                    .cloned()
                    .unwrap_or(json!(0))
            };
            let visitors_n = val("visitors").as_i64().unwrap_or(0);
            // Warm the shared `total_visitors` key so all concurrent/subsequent panels reuse it!
            let _ = cache
                .shared_total_visitors(tot_key, includes_today, allow_stale, move || async move {
                    Ok(visitors_n)
                })
                .await;
            let body = json!({
                "top_stats": [
                    { "name": "Unique visitors", "value": val("visitors"), "change": Value::Null, "graph_metric": "visitors" },
                    { "name": "Total visits", "value": val("visits"), "change": Value::Null, "graph_metric": "visits" },
                    { "name": "Total pageviews", "value": val("pageviews"), "change": Value::Null, "graph_metric": "pageviews" },
                    { "name": "Views per visit", "value": val("views_per_visit"), "change": Value::Null, "graph_metric": "views_per_visit" },
                    { "name": "Bounce rate", "value": val("bounce_rate"), "change": Value::Null, "graph_metric": "bounce_rate" },
                    { "name": "Visit duration", "value": val("visit_duration"), "change": Value::Null, "graph_metric": "visit_duration" }
                ],
                "interval": interval,
                "sample_percent": 100,
                "includes_imported": inc_imp,
                "from": from,
                "to": to,
            });
            serde_json::to_vec(&body)
                .map(Bytes::from)
                .map_err(|e| e.to_string())
        })
        .await;

    match res {
        Ok(b) => json_bytes_resp(b),
        Err(e) => bad_req(e),
    }
}

fn default_interval(period: &str) -> &'static str {
    match period {
        "realtime" => "minute",
        "day" => "hour",
        "12mo" | "year" | "all" => "month",
        _ => "date",
    }
}

/// `GET /api/stats/{domain}/main-graph`
async fn main_graph(
    State(st): State<AppState>,
    headers: HeaderMap,
    Path(domain): Path<String>,
    AxumQuery(p): AxumQuery<HashMap<String, String>>,
) -> Response {
    let period_raw = p.get("period").cloned().unwrap_or_else(|| "30d".into());
    let metric_str = p
        .get("metric")
        .cloned()
        .unwrap_or_else(|| "visitors".into());
    let metric = match Metric::parse(&metric_str) {
        Ok(m) => m,
        Err(e) => return bad_req(e.0),
    };
    let iv_str = p
        .get("interval")
        .map(String::as_str)
        .unwrap_or_else(|| default_interval(&period_raw));
    let Some(iv) = Interval::parse(iv_str) else {
        return bad_req(format!("invalid interval `{iv_str}`"));
    };
    let iv_name = match iv {
        Interval::Minute => "minute",
        Interval::Hour => "hour",
        Interval::Date => "day",
        Interval::Week => "week",
        Interval::Month => "month",
    };

    let (_, q, _, includes_today, allow_stale, base_key) =
        match build_dashboard_query(&st, &headers, &domain, p, false).await {
            Ok(v) => v,
            Err(r) => return r,
        };
    let key = format!("graph:{base_key}:m={metric_str}:iv={iv_name}");
    let pool = st.pool.clone();
    let inc_imp = q.include_imported;
    let res = st
        .stats_cache
        .get_or_compute(key, includes_today, allow_stale, move || async move {
            let series = sql::timeseries(&pool, &q, &[metric], iv)
                .await
                .map_err(|e| e.0)?;
            let mut labels = Vec::new();
            let mut plot = Vec::new();
            if let Some(arr) = series.as_array() {
                for row in arr {
                    labels.push(row.get("date").cloned().unwrap_or(json!("")));
                    plot.push(row.get(&metric_str).cloned().unwrap_or(json!(0)));
                }
            }
            let body = json!({
                "metric": metric_str,
                "plot": plot,
                "labels": labels,
                "interval": iv_name,
                "includes_imported": inc_imp,
            });
            serde_json::to_vec(&body)
                .map(Bytes::from)
                .map_err(|e| e.to_string())
        })
        .await;

    match res {
        Ok(b) => json_bytes_resp(b),
        Err(e) => bad_req(e),
    }
}

/// `GET /api/stats/{domain}/current-visitors`
async fn current_visitors(
    State(st): State<AppState>,
    headers: HeaderMap,
    Path(domain): Path<String>,
    AxumQuery(mut p): AxumQuery<HashMap<String, String>>,
) -> Response {
    p.insert("site_id".into(), domain);
    let site = match authorize(&st, &headers, &p).await {
        Ok(s) => s,
        Err(r) => return r,
    };
    match sql::current_visitors(&st.pool, site.id).await {
        Ok(n) => Json(n).into_response(),
        Err(e) => bad_req(e.to_string()),
    }
}

/// Shared breakdown handler for all CE dashboard panels (`/api/stats/{domain}/{panel}`).
/// Computes `percentage` from the single shared `total_visitors` instead of running a duplicate
/// `COUNT(DISTINCT user_id)` scan per panel!
async fn panel_breakdown(
    st: AppState,
    headers: HeaderMap,
    domain: String,
    p: HashMap<String, String>,
    panel: &'static str,
    prop: &'static str,
    key_rename: &'static str,
    extra_metrics: &'static [Metric],
    need_goals: bool,
) -> Response {
    let (limit, page) = parse_pagination(&p);
    let detailed = matches!(p.get("detailed").map(String::as_str), Some("true" | "1"));
    let (_, q, _, includes_today, allow_stale, base_key) =
        match build_dashboard_query(&st, &headers, &domain, p, need_goals).await {
            Ok(v) => v,
            Err(r) => return r,
        };
    let key = format!("bd:{panel}:{base_key}:l={limit}:p={page}:d={detailed}");
    let st_clone = st.clone();
    let base_key_clone = base_key.clone();
    let res = st
        .stats_cache
        .get_or_compute(key, includes_today, allow_stale, move || async move {
            let mut metrics = vec![Metric::Visitors];
            metrics.extend_from_slice(extra_metrics);
            if detailed {
                for m in [Metric::BounceRate, Metric::VisitDuration] {
                    if !metrics.contains(&m) {
                        metrics.push(m);
                    }
                }
            }
            let (mut rows_val, total_v) = tokio::try_join!(
                async {
                    sql::breakdown(&st_clone.pool, &q, prop, &metrics, limit, page)
                        .await
                        .map_err(|e| e.0)
                },
                get_shared_total_visitors(
                    &st_clone,
                    &q,
                    includes_today,
                    allow_stale,
                    &base_key_clone
                )
            )?;

            if prop == "visit:region" || prop == "visit:city" {
                geo_names::label(&st_clone.pool, prop, &mut rows_val).await;
            }

            let raw_key = pl_stats::query::property(prop)
                .map(|(_, k)| k)
                .unwrap_or_else(|_| "name".to_string());
            if let Some(arr) = rows_val.as_array_mut() {
                for row in arr.iter_mut() {
                    if let Some(obj) = row.as_object_mut() {
                        if raw_key.as_str() != key_rename {
                            if let Some(val) = obj.remove(&raw_key) {
                                obj.insert(key_rename.to_string(), val);
                            }
                        }
                        let v = obj.get("visitors").and_then(Value::as_i64).unwrap_or(0);
                        if need_goals {
                            let cr = if total_v > 0 {
                                ((v as f64 / total_v as f64) * 10000.0).round() / 100.0
                            } else {
                                0.0
                            };
                            obj.insert("conversion_rate".into(), json!(cr));
                        } else {
                            let pct = if total_v > 0 {
                                ((v as f64 / total_v as f64) * 1000.0).round() / 10.0
                            } else {
                                0.0
                            };
                            obj.insert("percentage".into(), json!(pct));
                        }
                    }
                }
            }
            serde_json::to_vec(&rows_val)
                .map(Bytes::from)
                .map_err(|e| e.to_string())
        })
        .await;

    match res {
        Ok(b) => json_bytes_resp(b),
        Err(e) => bad_req(e),
    }
}

async fn sources(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "sources", "visit:source", "name", &[], false).await
}
async fn channels(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "channels", "visit:channel", "name", &[], false).await
}
async fn utm_mediums(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "utm_mediums", "visit:utm_medium", "name", &[], false).await
}
async fn utm_sources(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "utm_sources", "visit:utm_source", "name", &[], false).await
}
async fn utm_campaigns(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "utm_campaigns", "visit:utm_campaign", "name", &[], false).await
}
async fn utm_contents(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "utm_contents", "visit:utm_content", "name", &[], false).await
}
async fn utm_terms(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "utm_terms", "visit:utm_term", "name", &[], false).await
}
async fn referrers(
    State(st): State<AppState>,
    h: HeaderMap,
    Path((d, src)): Path<(String, String)>,
    AxumQuery(mut p): AxumQuery<HashMap<String, String>>,
) -> Response {
    let extra = format!(r#"[["is","visit:source",["{}"]]]"#, src.replace('"', "\\\""));
    if !p.contains_key("filters") {
        p.insert("filters".into(), extra);
    }
    panel_breakdown(st, h, d, p, "referrers", "visit:referrer", "name", &[], false).await
}
async fn pages(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "pages", "event:page", "name", &[], false).await
}
async fn entry_pages(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(
        st,
        h,
        d,
        p,
        "entry-pages",
        "visit:entry_page",
        "name",
        &[Metric::Visits, Metric::VisitDuration, Metric::BounceRate],
        false,
    )
    .await
}
async fn exit_pages(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "exit-pages", "visit:exit_page", "name", &[Metric::Visits], false).await
}
async fn countries(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "countries", "visit:country", "code", &[], false).await
}
async fn regions(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "regions", "visit:region", "code", &[], false).await
}
async fn cities(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "cities", "visit:city", "code", &[], false).await
}
async fn browsers(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "browsers", "visit:browser", "name", &[], false).await
}
async fn browser_versions(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "browser-versions", "visit:browser_version", "name", &[], false).await
}
async fn operating_systems(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "os", "visit:os", "name", &[], false).await
}
async fn operating_system_versions(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "os-versions", "visit:os_version", "name", &[], false).await
}
async fn screen_sizes(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "screen-sizes", "visit:device", "name", &[], false).await
}
async fn conversions(State(st): State<AppState>, h: HeaderMap, Path(d): Path<String>, AxumQuery(p): AxumQuery<HashMap<String, String>>) -> Response {
    panel_breakdown(st, h, d, p, "conversions", "event:goal", "name", &[Metric::Events], true).await
}

async fn custom_prop_values(
    State(st): State<AppState>,
    h: HeaderMap,
    Path((d, prop_key)): Path<(String, String)>,
    AxumQuery(p): AxumQuery<HashMap<String, String>>,
) -> Response {
    let (limit, page) = parse_pagination(&p);
    let (_, q, _, includes_today, allow_stale, base_key) =
        match build_dashboard_query(&st, &h, &d, p, false).await {
            Ok(v) => v,
            Err(r) => return r,
        };
    let prop = format!("event:props:{prop_key}");
    let key = format!("bd:prop:{prop_key}:{base_key}:l={limit}:p={page}");
    let pool = st.pool.clone();
    let res = st
        .stats_cache
        .get_or_compute(key, includes_today, allow_stale, move || async move {
            let v = sql::breakdown(
                &pool,
                &q,
                &prop,
                &[Metric::Visitors, Metric::Events, Metric::Percentage],
                limit,
                page,
            )
            .await
            .map_err(|e| e.0)?;
            serde_json::to_vec(&v)
                .map(Bytes::from)
                .map_err(|e| e.to_string())
        })
        .await;
    match res {
        Ok(b) => json_bytes_resp(b),
        Err(e) => bad_req(e),
    }
}

async fn funnel(
    State(st): State<AppState>,
    h: HeaderMap,
    Path((d, funnel_id)): Path<(String, i64)>,
    AxumQuery(p): AxumQuery<HashMap<String, String>>,
) -> Response {
    let (site, q, _, _, _, _) = match build_dashboard_query(&st, &h, &d, p, true).await {
        Ok(v) => v,
        Err(r) => return r,
    };
    let step_goal_ids: Vec<i64> = pl_db::sqlx::query_scalar(
        "SELECT fs.goal_id FROM funnel_steps fs
         JOIN funnels f ON f.id = fs.funnel_id
         WHERE f.id = $1 AND f.site_id = $2 ORDER BY fs.step_order",
    )
    .bind(funnel_id)
    .bind(site.id)
    .fetch_all(&st.pool)
    .await
    .unwrap_or_default();
    let steps: Vec<_> = step_goal_ids
        .iter()
        .filter_map(|gid| q.goals.iter().find(|g| g.id == *gid).cloned())
        .collect();
    match sql::funnel_steps(&st.pool, &q, &steps).await {
        Ok(counts) => {
            let first = counts.first().copied().unwrap_or(0);
            let out: Vec<Value> = steps
                .iter()
                .zip(counts)
                .map(|(g, n)| {
                    let cr = if first > 0 {
                        ((n as f64 / first as f64) * 10000.0).round() / 100.0
                    } else {
                        0.0
                    };
                    json!({ "label": g.display_name, "visitors": n, "conversion_rate": cr })
                })
                .collect();
            Json(json!({ "steps": out })).into_response()
        }
        Err(e) => bad_req(e.0),
    }
}
