//! Dashboard CSV export: `GET /:domain/export` (`StatsController.csv_export`), a zip of one
//! CSV per dashboard report for the current period and filters.

use std::collections::HashMap;

use axum::extract::{Path, Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use pl_stats::query::{Column, Metric};
use pl_stats::sql::{self, Interval};
use serde_json::Value;

use crate::api::{authorize, build_query, AppState};

use Metric::*;

/// One report: file, property, row limit, metrics and `(result key, CSV header)` columns,
/// plain and with a top-level goal filter.
struct Report {
    file: &'static str,
    prop: &'static str,
    limit: i64,
    plain: (&'static [Metric], &'static [(&'static str, &'static str)]),
    goal: (&'static [Metric], &'static [(&'static str, &'static str)]),
}

const SRC_PLAIN: (&[Metric], &[(&str, &str)]) = (
    &[Visitors, BounceRate, VisitDuration],
    &[
        ("name", "name"),
        ("visitors", "visitors"),
        ("bounce_rate", "bounce_rate"),
        ("visit_duration", "visit_duration"),
    ],
);
const GOAL: (&[Metric], &[(&str, &str)]) = (
    &[Visitors, ConversionRate],
    &[
        ("name", "name"),
        ("visitors", "conversions"),
        ("conversion_rate", "conversion_rate"),
    ],
);
const VIS: (&[Metric], &[(&str, &str)]) =
    (&[Visitors], &[("name", "name"), ("visitors", "visitors")]);
const VERSION_PLAIN: (&[Metric], &[(&str, &str)]) = (
    &[Visitors],
    &[
        ("name", "name"),
        ("version", "version"),
        ("visitors", "visitors"),
    ],
);
const VERSION_GOAL: (&[Metric], &[(&str, &str)]) = (
    &[Visitors, ConversionRate],
    &[
        ("name", "name"),
        ("version", "version"),
        ("visitors", "conversions"),
        ("conversion_rate", "conversion_rate"),
    ],
);

const fn src(file: &'static str, prop: &'static str) -> Report {
    Report {
        file,
        prop,
        limit: 300,
        plain: SRC_PLAIN,
        goal: GOAL,
    }
}

const fn simple(file: &'static str, prop: &'static str) -> Report {
    Report {
        file,
        prop,
        limit: 300,
        plain: VIS,
        goal: GOAL,
    }
}

const REPORTS: &[Report] = &[
    simple("browsers.csv", "visit:browser"),
    Report {
        file: "browser_versions.csv",
        prop: "visit:browser_version",
        limit: 300,
        plain: VERSION_PLAIN,
        goal: VERSION_GOAL,
    },
    src("channels.csv", "visit:channel"),
    simple("cities.csv", "visit:city"),
    Report {
        file: "conversions.csv",
        prop: "event:goal",
        limit: 300,
        plain: (
            &[Visitors, Events],
            &[
                ("name", "name"),
                ("visitors", "unique_conversions"),
                ("events", "total_conversions"),
            ],
        ),
        goal: (
            &[Visitors, Events],
            &[
                ("name", "name"),
                ("visitors", "unique_conversions"),
                ("events", "total_conversions"),
            ],
        ),
    },
    simple("countries.csv", "visit:country"),
    simple("devices.csv", "visit:device"),
    Report {
        file: "entry_pages.csv",
        prop: "visit:entry_page",
        limit: 300,
        plain: (
            &[Visitors, Visits, BounceRate, VisitDuration],
            &[
                ("name", "name"),
                ("visitors", "unique_entrances"),
                ("visits", "total_entrances"),
                ("bounce_rate", "bounce_rate"),
                ("visit_duration", "visit_duration"),
            ],
        ),
        goal: GOAL,
    },
    Report {
        file: "exit_pages.csv",
        prop: "visit:exit_page",
        limit: 100,
        plain: (
            &[Visitors, Visits],
            &[
                ("name", "name"),
                ("visitors", "unique_exits"),
                ("visits", "total_exits"),
                ("exit_rate", "exit_rate"),
            ],
        ),
        goal: GOAL,
    },
    simple("operating_systems.csv", "visit:os"),
    Report {
        file: "operating_system_versions.csv",
        prop: "visit:os_version",
        limit: 300,
        plain: VERSION_PLAIN,
        goal: VERSION_GOAL,
    },
    Report {
        file: "pages.csv",
        prop: "event:page",
        limit: 100,
        plain: (
            &[Visitors, Pageviews, BounceRate, TimeOnPage, ScrollDepth],
            &[
                ("name", "name"),
                ("visitors", "visitors"),
                ("pageviews", "pageviews"),
                ("bounce_rate", "bounce_rate"),
                ("time_on_page", "time_on_page"),
                ("scroll_depth", "scroll_depth"),
            ],
        ),
        goal: GOAL,
    },
    src("referrers.csv", "visit:referrer"),
    simple("regions.csv", "visit:region"),
    src("sources.csv", "visit:source"),
    src("utm_campaigns.csv", "visit:utm_campaign"),
    src("utm_contents.csv", "visit:utm_content"),
    src("utm_mediums.csv", "visit:utm_medium"),
    src("utm_sources.csv", "visit:utm_source"),
    src("utm_terms.csv", "visit:utm_term"),
];

/// RFC 4180 field (NimbleCSV.RFC4180): quoted when it holds a comma, quote or line break.
fn field(v: &Value) -> String {
    let s = match v {
        Value::Null => String::new(),
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        other => other.to_string(),
    };
    if s.contains([',', '"', '\n', '\r']) {
        format!("\"{}\"", s.replace('"', "\"\""))
    } else {
        s
    }
}

fn csv(headers: &[&str], rows: &[Vec<Value>]) -> Vec<u8> {
    let mut out = headers.join(",");
    out.push_str("\r\n");
    for r in rows {
        out.push_str(&r.iter().map(field).collect::<Vec<_>>().join(","));
        out.push_str("\r\n");
    }
    out.into_bytes()
}

async fn names(st: &AppState, codes: Vec<String>) -> HashMap<String, String> {
    let rows: Vec<(String, String)> =
        pl_db::sqlx::query_as("SELECT id, name FROM location_data WHERE id = ANY($1)")
            .bind(&codes)
            .fetch_all(&st.pool)
            .await
            .unwrap_or_default();
    rows.into_iter().collect()
}

/// `GET /:domain/export`.
pub async fn export(
    State(st): State<AppState>,
    headers: HeaderMap,
    Path(domain): Path<String>,
    Query(mut p): Query<HashMap<String, String>>,
) -> Response {
    p.insert("site_id".into(), domain.clone());
    let site = match authorize(&st, &headers, &p).await {
        Ok(s) => s,
        Err(r) => return r,
    };
    let mut q = match build_query(&st, &site, &p).await {
        Ok(q) => q,
        Err(r) => return r,
    };
    if q.goals.is_empty() {
        q.goals = sql::load_goals(&st.pool, site.id).await.unwrap_or_default();
    }
    let interval = match p.get("interval").filter(|s| !s.is_empty()) {
        Some(raw) => match Interval::parse(raw) {
            Some(i) => i,
            None => return (StatusCode::BAD_REQUEST, "").into_response(),
        },
        None => match p.get("period").map(String::as_str) {
            Some("realtime" | "30m") => Interval::Minute,
            Some("day") => Interval::Hour,
            Some("6mo" | "12mo" | "year") => Interval::Month,
            _ => Interval::Date,
        },
    };
    let goal_filter = q
        .filters
        .iter()
        .any(|f| f.tree.is_none() && f.column == Column::Goal);
    let mut files: Vec<(String, Vec<u8>)> = vec![];

    for r in REPORTS {
        let (metrics, cols) = if goal_filter { r.goal } else { r.plain };
        let Ok(Value::Array(rows)) =
            sql::breakdown(&st.pool, &q, r.prop, metrics, r.limit, 1).await
        else {
            continue;
        };
        let key = sql::result_key(r.prop);
        let mut rows: Vec<serde_json::Map<String, Value>> = rows
            .into_iter()
            .filter_map(|v| match v {
                Value::Object(o) => Some(o),
                _ => None,
            })
            .collect();
        // Names: versions keep `name` = browser/os; geography uses place names.
        let geo = matches!(r.prop, "visit:country" | "visit:region" | "visit:city");
        let lookup = if geo {
            names(
                &st,
                rows.iter()
                    .filter_map(|o| o.get(&key).and_then(Value::as_str).map(String::from))
                    .collect(),
            )
            .await
        } else {
            HashMap::new()
        };
        for o in &mut rows {
            let raw = o.get(&key).cloned().unwrap_or(Value::Null);
            let name = match r.prop {
                "visit:browser_version" => {
                    o.insert("version".into(), raw);
                    o.get("browser").cloned().unwrap_or(Value::Null)
                }
                "visit:os_version" => {
                    o.insert("version".into(), raw);
                    o.get("os").cloned().unwrap_or(Value::Null)
                }
                _ if geo => {
                    let code = raw.as_str().unwrap_or_default().to_string();
                    let n = lookup.get(&code).cloned();
                    Value::String(match (r.prop, n) {
                        (_, Some(n)) => n,
                        ("visit:city", None) => "N/A".into(),
                        (_, None) => code,
                    })
                }
                _ => raw,
            };
            o.insert("name".into(), name);
        }
        if r.prop == "visit:exit_page" && !goal_filter {
            // exit_rate = exits / pageviews of that page (`:exit_rate`).
            let pages: Vec<String> = rows
                .iter()
                .filter_map(|o| o.get("name").and_then(Value::as_str).map(String::from))
                .collect();
            let mut pq = q.clone();
            pq.filters.push(pl_stats::Filter::leaf(
                Column::Event("pathname"),
                false,
                pages,
                None,
            ));
            let pv: HashMap<String, i64> =
                match sql::breakdown(&st.pool, &pq, "event:page", &[Pageviews], 1000, 1).await {
                    Ok(Value::Array(a)) => a
                        .iter()
                        .filter_map(|o| {
                            Some((
                                o.get("page")?.as_str()?.to_string(),
                                o.get("pageviews")?.as_i64()?,
                            ))
                        })
                        .collect(),
                    _ => HashMap::new(),
                };
            for o in &mut rows {
                let name = o.get("name").and_then(Value::as_str).unwrap_or("");
                let exits = o.get("visits").and_then(Value::as_i64).unwrap_or(0);
                let rate = match pv.get(name) {
                    Some(&p) if p > 0 => {
                        Value::from(((exits as f64 / p as f64) * 1000.0).round() / 10.0)
                    }
                    _ => Value::Null,
                };
                o.insert("exit_rate".into(), rate);
            }
        }
        let headers: Vec<&str> = cols.iter().map(|c| c.1).collect();
        let data: Vec<Vec<Value>> = rows
            .iter()
            .map(|o| {
                cols.iter()
                    .map(|c| o.get(c.0).cloned().unwrap_or(Value::Null))
                    .collect()
            })
            .collect();
        files.push((r.file.to_string(), csv(&headers, &data)));
    }

    // custom_props.csv: every property seen in the period.
    if let Ok(keys) = sql::prop_key_suggestions(&st.pool, &q, "%").await {
        if !keys.is_empty() {
            let last = if goal_filter {
                ConversionRate
            } else {
                Percentage
            };
            let mut data = vec![];
            for k in keys {
                let prop = format!("event:props:{k}");
                if let Ok(Value::Array(rows)) =
                    sql::breakdown(&st.pool, &q, &prop, &[Visitors, Events, last], 300, 1).await
                {
                    for o in rows {
                        data.push(vec![
                            Value::String(k.clone()),
                            o.get(&k).cloned().unwrap_or(Value::Null),
                            o.get("visitors").cloned().unwrap_or(Value::Null),
                            o.get("events").cloned().unwrap_or(Value::Null),
                            o.get(last.name()).cloned().unwrap_or(Value::Null),
                        ]);
                    }
                }
            }
            files.push((
                "custom_props.csv".into(),
                csv(
                    &["property", "value", "visitors", "events", last.name()],
                    &data,
                ),
            ));
        }
    }

    // visitors.csv: the main graph.
    let (metrics, headers): (Vec<Metric>, Vec<&str>) = if goal_filter {
        (
            vec![Visitors, Events, ConversionRate],
            vec![
                "date",
                "unique_conversions",
                "total_conversions",
                "conversion_rate",
            ],
        )
    } else {
        let mut m = vec![
            Visitors,
            Pageviews,
            Visits,
            ViewsPerVisit,
            BounceRate,
            VisitDuration,
        ];
        let page_filter = q
            .filters
            .iter()
            .flat_map(|f| f.leaves(false))
            .any(|f| f.column == Column::Event("pathname"));
        if page_filter && !q.include_imported {
            m.push(ScrollDepth);
        }
        let mut h = vec!["date"];
        h.extend(m.iter().map(|x| x.name()));
        (m, h)
    };
    if let Ok(Value::Array(rows)) = sql::timeseries(&st.pool, &q, &metrics, interval).await {
        let data: Vec<Vec<Value>> = rows
            .iter()
            .map(|o| {
                std::iter::once(o.get("date").cloned().unwrap_or(Value::Null))
                    .chain(
                        metrics
                            .iter()
                            .map(|m| o.get(m.name()).cloned().unwrap_or(Value::Null)),
                    )
                    .collect()
            })
            .collect();
        files.push(("visitors.csv".into(), csv(&headers, &data)));
    }
    files.sort_by(|a, b| a.0.cmp(&b.0));

    let now = time::OffsetDateTime::now_utc();
    let mtime =
        pl_io::zip::DosTime::from_datetime(time::PrimitiveDateTime::new(now.date(), now.time()));
    let mut zw = pl_io::zip::ZipWriter::new(Vec::new());
    for (name, data) in &files {
        let ok = zw.start_entry(name, mtime).is_ok()
            && zw.write_data(data).is_ok()
            && zw.finish_entry().is_ok();
        if !ok {
            return (StatusCode::INTERNAL_SERVER_ERROR, "zip failed").into_response();
        }
    }
    let Ok(zip) = zw.finish() else {
        return (StatusCode::INTERNAL_SERVER_ERROR, "zip failed").into_response();
    };
    let filename = format!(
        "Plausible export {} {}  to {} .zip",
        site.domain, q.range.from, q.range.to
    );
    (
        [
            (header::CONTENT_TYPE, "application/zip".to_string()),
            (
                header::CONTENT_DISPOSITION,
                format!("attachment; filename=\"{filename}\""),
            ),
        ],
        zip,
    )
        .into_response()
}
