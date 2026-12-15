//! Stats API v2: `POST /api/v2/query` (`ExternalQueryApiController`, `ApiQueryParser`,
//! `QueryBuilder` validations, `QueryRunner`, `QueryResult`), on the same SQL engine as v1.

use std::collections::HashMap;

use axum::extract::State;
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use pl_stats::period::DateRange;
use pl_stats::query::{
    blank_label, contains_regex, page_regex, property, Column, Filter, Goal, Metric, Tree,
};
use pl_stats::sql::{self, Dim, Interval, OrderKey, Page, TOTAL_ROWS};
use serde_json::{json, Map, Value};
use time::{Date, Duration, PrimitiveDateTime};

use crate::api::{authorize, stats_start, AppState};

fn bad(msg: impl Into<String>) -> Response {
    (
        StatusCode::BAD_REQUEST,
        Json(json!({ "error": msg.into() })),
    )
        .into_response()
}

/// Elixir's `inspect/1` for JSON input, as CE puts it in error messages.
fn i(v: &Value) -> String {
    match v {
        Value::Array(a) => format!("[{}]", a.iter().map(i).collect::<Vec<_>>().join(", ")),
        Value::Object(o) => format!(
            "%{{{}}}",
            o.iter()
                .map(|(k, v)| format!("\"{k}\" => {}", i(v)))
                .collect::<Vec<_>>()
                .join(", ")
        ),
        v => v.to_string(),
    }
}

const SIMPLE_DIMS: &[&str] = &[
    "event:name",
    "event:page",
    "event:hostname",
    "visit:source",
    "visit:channel",
    "visit:referrer",
    "visit:utm_medium",
    "visit:utm_source",
    "visit:utm_campaign",
    "visit:utm_content",
    "visit:utm_term",
    "visit:screen",
    "visit:device",
    "visit:browser",
    "visit:browser_version",
    "visit:os",
    "visit:os_version",
    "visit:country",
    "visit:region",
    "visit:city",
    "visit:country_name",
    "visit:region_name",
    "visit:city_name",
    "visit:entry_page",
    "visit:exit_page",
    "visit:entry_page_hostname",
    "visit:exit_page_hostname",
];

fn valid_filter_dim(d: &str) -> bool {
    SIMPLE_DIMS.contains(&d)
        || d.strip_prefix("event:props:")
            .is_some_and(|k| !k.is_empty())
}

fn time_interval(d: &str) -> Option<Interval> {
    Some(match d {
        "time:hour" => Interval::Hour,
        "time:day" => Interval::Date,
        "time:week" => Interval::Week,
        "time:month" => Interval::Month,
        _ => return None,
    })
}

enum InputRange {
    Day,
    Month,
    Year,
    All,
    LastDays(i64),
    LastMonths(i32),
    Dates(Date, Date),
    DateTimes(String, String),
}

fn parse_date_range(v: Option<&Value>) -> Result<InputRange, String> {
    let invalid = |v: &Value| format!("Invalid date_range {}", i(v));
    let Some(v) = v else {
        return Err("#: Required property date_range was not present.".into());
    };
    match v {
        Value::String(s) => Ok(match s.as_str() {
            "day" => InputRange::Day,
            "month" => InputRange::Month,
            "year" => InputRange::Year,
            "all" => InputRange::All,
            s => {
                if let Some(n) = s.strip_suffix("mo").and_then(|n| n.parse::<i32>().ok()) {
                    if (1..=100).contains(&n) {
                        return Ok(InputRange::LastMonths(n));
                    }
                } else if let Some(n) = s.strip_suffix('d').and_then(|n| n.parse::<i64>().ok()) {
                    if (1..=5000).contains(&n) {
                        return Ok(InputRange::LastDays(n));
                    }
                }
                return Err(invalid(v));
            }
        }),
        Value::Array(a) if a.len() == 2 => {
            let (Some(f), Some(t)) = (a[0].as_str(), a[1].as_str()) else {
                return Err(invalid(v));
            };
            let fmt = time::macros::format_description!("[year]-[month]-[day]");
            match (Date::parse(f, &fmt), Date::parse(t, &fmt)) {
                (Ok(f), Ok(t)) => {
                    if t < f {
                        return Err(invalid(v));
                    }
                    Ok(InputRange::Dates(f, t))
                }
                _ => {
                    let rfc = &time::format_description::well_known::Rfc3339;
                    match (
                        time::OffsetDateTime::parse(f, rfc),
                        time::OffsetDateTime::parse(t, rfc),
                    ) {
                        (Ok(a), Ok(b)) if a <= b => {
                            Ok(InputRange::DateTimes(f.to_string(), t.to_string()))
                        }
                        _ => Err(invalid(v)),
                    }
                }
            }
        }
        _ => Err(invalid(v)),
    }
}

fn shift_months(d: Date, n: i32) -> Date {
    let total = d.year() * 12 + (d.month() as i32 - 1) + n;
    let (y, m) = (total.div_euclid(12), total.rem_euclid(12) + 1);
    Date::from_calendar_date(y, time::Month::try_from(m as u8).unwrap(), 1).unwrap()
}

fn end_of_month(d: Date) -> Date {
    shift_months(d, 1) - Duration::days(1)
}

/// Parsing context: the site's goals, for goal filters.
struct Ctx<'a> {
    goals: &'a [Goal],
    segments: &'a HashMap<i64, Value>,
}

fn parse_filter(ctx: &Ctx, f: &Value, depth: usize) -> Result<Vec<Filter>, String> {
    let invalid = || format!("Invalid filter '{}'.", i(f));
    let arr = f.as_array().ok_or_else(invalid)?;
    let op = arr.first().and_then(Value::as_str).unwrap_or("");
    match op {
        "and" | "or" => {
            let children = arr
                .get(1)
                .and_then(Value::as_array)
                .filter(|c| !c.is_empty() && arr.len() == 2)
                .ok_or_else(invalid)?;
            let mut out = vec![];
            for c in children {
                out.extend(parse_filter(ctx, c, depth + 1)?);
            }
            Ok(vec![Filter::tree(
                if op == "and" {
                    Tree::And(out)
                } else {
                    Tree::Or(out)
                },
                false,
            )])
        }
        "not" | "has_done" | "has_not_done" => {
            if arr.len() != 2 {
                return Err(invalid());
            }
            // validate_toplevel_only_filter_dimension ignores behavioral filters.
            let inner_depth = if op == "not" { depth + 1 } else { 0 };
            let inner = parse_filter(ctx, &arr[1], inner_depth)?;
            Ok(vec![match op {
                "not" => Filter::tree(Tree::And(inner), true),
                "has_done" => Filter::tree(Tree::HasDone(inner), false),
                _ => Filter::tree(Tree::HasDone(inner), true),
            }])
        }
        "is"
        | "is_not"
        | "contains"
        | "contains_not"
        | "matches"
        | "matches_not"
        | "matches_wildcard"
        | "matches_wildcard_not" => {
            if !(3..=4).contains(&arr.len()) {
                return Err(invalid());
            }
            let dim = arr[1].as_str().ok_or_else(invalid)?;
            let clauses = arr[2].as_array().ok_or_else(invalid)?;
            let modifiers = arr.get(3);
            let ci = match modifiers {
                None => false,
                Some(Value::Object(m)) => {
                    if m.keys().any(|k| k != "case_sensitive") || op.starts_with("matches") {
                        return Err(invalid());
                    }
                    m.get("case_sensitive").and_then(Value::as_bool) == Some(false)
                }
                Some(_) => return Err(invalid()),
            };
            if dim == "segment" {
                if op != "is" || depth > 0 {
                    return Err(invalid());
                }
                let ids: Vec<i64> = clauses
                    .iter()
                    .map(|c| c.as_i64().ok_or_else(invalid))
                    .collect::<Result<_, _>>()?;
                let mut groups = vec![];
                for id in &ids {
                    let seg = ctx.segments.get(id).ok_or_else(|| {
                        "Invalid filters. Some segments don't exist or aren't accessible."
                            .to_string()
                    })?;
                    let mut fs = vec![];
                    for sf in seg.as_array().into_iter().flatten() {
                        fs.extend(parse_filter(ctx, sf, 0)?);
                    }
                    groups.push(fs);
                }
                // Segments.Filters.expand_first_level_and_filters: one segment's filters
                // become top-level filters.
                return Ok(if groups.len() == 1 {
                    groups.pop().unwrap()
                } else {
                    vec![Filter::tree(
                        Tree::Or(
                            groups
                                .into_iter()
                                .map(|g| Filter::tree(Tree::And(g), false))
                                .collect(),
                        ),
                        false,
                    )]
                });
            }
            let goal = dim == "event:goal";
            if goal && !matches!(op, "is" | "contains") {
                return Err(invalid());
            }
            if !goal && !valid_filter_dim(dim) {
                return Err(format!(
                    "Invalid filter dimension '{}'.",
                    i(&Value::String(dim.into()))
                ));
            }
            if goal && depth > 0 {
                return Err(
                    "Invalid filters. Dimension `event:goal` can only be filtered at the top level."
                        .into(),
                );
            }
            if dim == "event:hostname" && depth > 0 {
                return Err("Invalid filters. Dimension `event:hostname` can only be filtered at the top level.".into());
            }
            let values: Vec<String> = if dim == "visit:city" {
                clauses
                    .iter()
                    .map(|c| match c {
                        Value::Number(n) if n.is_i64() => Ok(n.to_string()),
                        Value::String(s) => Ok(s.clone()),
                        _ => Err(invalid()),
                    })
                    .collect::<Result<_, _>>()?
            } else {
                clauses
                    .iter()
                    .map(|c| c.as_str().map(String::from).ok_or_else(invalid))
                    .collect::<Result<_, _>>()?
            };
            if dim == "visit:country"
                && matches!(op, "is" | "is_not")
                && values.iter().any(|v| v.chars().count() != 2)
            {
                return Err("Invalid visit:country filter, visit:country needs to be a valid 2-letter country code.".into());
            }
            let column = property(dim).map_err(|e| e.0)?.0;
            let negate = op.ends_with("_not");
            if goal {
                // Resolve to goal display names.
                let names: Vec<String> = if op == "is" {
                    for v in &values {
                        let configured = ctx.goals.iter().any(|g| &g.display_name == v);
                        let matches_ci = ci
                            && ctx
                                .goals
                                .iter()
                                .any(|g| g.display_name.to_lowercase() == v.to_lowercase());
                        if !configured && !matches_ci {
                            return Err(format!("Invalid filters. The goal `{v}` is not configured for this site. Find out how to configure goals here: https://plausible.io/docs/stats-api#filtering-by-goals"));
                        }
                    }
                    ctx.goals
                        .iter()
                        .filter(|g| {
                            values.iter().any(|v| {
                                if ci {
                                    v.to_lowercase() == g.display_name.to_lowercase()
                                } else {
                                    v == &g.display_name
                                }
                            })
                        })
                        .map(|g| g.display_name.clone())
                        .collect()
                } else {
                    ctx.goals
                        .iter()
                        .filter(|g| {
                            values.iter().any(|v| {
                                if ci {
                                    g.display_name.to_lowercase().contains(&v.to_lowercase())
                                } else {
                                    g.display_name.contains(v.as_str())
                                }
                            })
                        })
                        .map(|g| g.display_name.clone())
                        .collect()
                };
                return Ok(vec![Filter::leaf(Column::Goal, false, names, None)]);
            }
            let mut f = match op.trim_end_matches("_not") {
                "is" => Filter::leaf(column, negate, values, None),
                "contains" => Filter::leaf(column, negate, vec![], Some(contains_regex(&values))),
                "matches" => {
                    let alts: Vec<String> = values.iter().map(|v| format!("(?:{v})")).collect();
                    Filter::leaf(column, negate, vec![], Some(alts.join("|")))
                }
                _ => {
                    let alts: Vec<String> = values
                        .iter()
                        .map(|v| {
                            page_regex(v)
                                .trim_start_matches('^')
                                .trim_end_matches('$')
                                .to_string()
                        })
                        .collect();
                    Filter::leaf(
                        column,
                        negate,
                        vec![],
                        Some(format!("^(?:{})$", alts.join("|"))),
                    )
                }
            };
            f.ci = ci;
            Ok(vec![f])
        }
        _ => Err(format!("Unknown operator for filter '{}'.", i(f))),
    }
}

/// Filters that apply to `event:page` outside `has_done` (`filtering_on_dimension?`).
fn filters_on(filters: &[Filter], col: &Column) -> bool {
    filters
        .iter()
        .flat_map(|f| f.leaves(false))
        .any(|l| &l.column == col)
}

fn toplevel_on(filters: &[Filter], col: &Column) -> bool {
    filters.iter().any(|f| f.tree.is_none() && &f.column == col)
}

fn behavioral_ok(filters: &[Filter], inside: bool) -> Result<(), String> {
    for f in filters {
        match f.tree.as_deref() {
            Some(Tree::HasDone(fs)) => {
                if inside {
                    return Err("Invalid filters. Behavioral filters (has_done, has_not_done) cannot be nested.".into());
                }
                behavioral_ok(fs, true)?;
            }
            Some(Tree::And(fs) | Tree::Or(fs)) => behavioral_ok(fs, inside)?,
            None => {
                let event_dim = matches!(f.column, Column::Goal | Column::Prop(_))
                    || matches!(f.column, Column::Event("name" | "pathname" | "hostname"));
                if inside && !event_dim {
                    return Err("Invalid filters. Behavioral filters (has_done, has_not_done) can only be used with event dimension filters.".into());
                }
            }
        }
    }
    Ok(())
}

fn session_metric(m: Metric) -> bool {
    matches!(
        m,
        Metric::BounceRate | Metric::VisitDuration | Metric::ViewsPerVisit | Metric::Visits
    )
}

/// `POST /api/v2/query`.
pub async fn query(
    State(st): State<AppState>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    match run(&st, &headers, &body).await {
        Ok(v) => Json(v).into_response(),
        Err(r) => r,
    }
}

async fn run(st: &AppState, headers: &HeaderMap, body: &Value) -> Result<Value, Response> {
    let Some(obj) = body.as_object() else {
        return Err(bad("#: Type mismatch. Expected Object but got Array."));
    };
    let mut p = HashMap::new();
    if let Some(s) = obj.get("site_id").and_then(Value::as_str) {
        p.insert("site_id".to_string(), s.to_string());
    }
    let site = authorize(st, headers, &p).await?;
    for k in obj.keys() {
        if ![
            "site_id",
            "metrics",
            "date_range",
            "dimensions",
            "filters",
            "order_by",
            "include",
            "pagination",
        ]
        .contains(&k.as_str())
        {
            return Err(bad(format!(
                "#: Schema does not allow additional properties. ({k})"
            )));
        }
    }

    // metrics
    let metrics_v = obj
        .get("metrics")
        .and_then(Value::as_array)
        .filter(|a| !a.is_empty())
        .ok_or_else(|| bad("#/metrics: Expected a minimum of 1 items but got 0."))?;
    let mut metrics = vec![];
    for m in metrics_v {
        let parsed = m
            .as_str()
            .and_then(|s| Metric::parse(s).ok())
            .ok_or_else(|| bad(format!("Unknown metric '{}'.", i(m))))?;
        if metrics.contains(&parsed) {
            return Err(bad(
                "#/metrics: Expected items to be unique but they were not.",
            ));
        }
        metrics.push(parsed);
    }

    // date range
    let input = parse_date_range(obj.get("date_range")).map_err(bad)?;
    let include = obj
        .get("include")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    for (k, v) in &include {
        if ![
            "time_labels",
            "imports",
            "total_rows",
            "trim_relative_date_range",
        ]
        .contains(&k.as_str())
            || !v.is_boolean()
        {
            return Err(bad(format!("#/include: Invalid include '{k}'.")));
        }
    }
    let inc = |k: &str| include.get(k).and_then(Value::as_bool).unwrap_or(false);
    let today = sql::today_in(&st.pool, &site.timezone)
        .await
        .map_err(|e| bad(e.to_string()))?;
    let trim = inc("trim_relative_date_range");
    let mut utc_bounds = None;
    let range = match &input {
        InputRange::Day => DateRange {
            from: today,
            to: today,
        },
        InputRange::Month => {
            let from = today.replace_day(1).unwrap();
            DateRange {
                from,
                to: if trim { today } else { end_of_month(from) },
            }
        }
        InputRange::Year => {
            let from = Date::from_calendar_date(today.year(), time::Month::January, 1).unwrap();
            let to = Date::from_calendar_date(today.year(), time::Month::December, 31).unwrap();
            DateRange {
                from,
                to: if trim { today } else { to },
            }
        }
        InputRange::All => DateRange {
            from: stats_start(st, site.id, &site.timezone)
                .await
                .unwrap_or(today)
                .min(today),
            to: today,
        },
        InputRange::LastDays(n) => DateRange {
            from: today - Duration::days(*n),
            to: today - Duration::days(1),
        },
        InputRange::LastMonths(n) => {
            let first_this = today.replace_day(1).unwrap();
            DateRange {
                from: shift_months(first_this, -n),
                to: first_this - Duration::days(1),
            }
        }
        InputRange::Dates(f, t) => DateRange { from: *f, to: *t },
        InputRange::DateTimes(f, t) => {
            let row: (PrimitiveDateTime, PrimitiveDateTime, Date, Date) =
                pl_db::sqlx::query_as(
                    "SELECT $1::timestamptz AT TIME ZONE 'UTC', $2::timestamptz AT TIME ZONE 'UTC',
                            ($1::timestamptz AT TIME ZONE $3)::date, ($2::timestamptz AT TIME ZONE $3)::date",
                )
                .bind(f)
                .bind(t)
                .bind(&site.timezone)
                .fetch_one(&st.pool)
                .await
                .map_err(|e| bad(e.to_string()))?;
            utc_bounds = Some((row.0, row.1));
            DateRange {
                from: row.2,
                to: row.3,
            }
        }
    };

    // dimensions
    let dims_v: Vec<Value> = match obj.get("dimensions") {
        None => vec![],
        Some(Value::Array(a)) => a.clone(),
        Some(_) => return Err(bad("#/dimensions: Type mismatch. Expected Array.")),
    };
    let mut dim_names: Vec<String> = vec![];
    for d in &dims_v {
        let s = d
            .as_str()
            .filter(|s| {
                valid_filter_dim(s)
                    || *s == "event:goal"
                    || *s == "time"
                    || time_interval(s).is_some()
            })
            .ok_or_else(|| {
                bad(format!(
                    "Invalid dimensions '{}'.",
                    i(&Value::Array(dims_v.clone()))
                ))
            })?;
        if dim_names.iter().any(|x| x == s) {
            return Err(bad(
                "#/dimensions: Expected items to be unique but they were not.",
            ));
        }
        dim_names.push(s.to_string());
    }
    if dim_names.iter().filter(|d| d.starts_with("time")).count() > 1 {
        return Err(bad(
            "Invalid dimensions. Only one time dimension is allowed.",
        ));
    }
    // QueryOptimizer.update_group_by_time: "time" -> granularity for the range.
    let span_days = (range.to - range.from).whole_days() + 1;
    let auto_time = match utc_bounds {
        Some((a, b)) if (b - a).whole_hours() <= 48 => "time:hour",
        None if span_days <= 2 => "time:hour",
        _ if span_days <= 41 => "time:day",
        _ if span_days <= 7 * 53 => "time:week",
        _ => "time:month",
    };
    for d in &mut dim_names {
        if d == "time" {
            *d = auto_time.to_string();
        }
    }
    let dims: Vec<Dim> = dim_names
        .iter()
        .map(|d| match time_interval(d) {
            Some(iv) => Dim::Time(iv),
            None => Dim::Prop(d.clone()),
        })
        .collect();

    // filters (goals and segments are loaded for parsing)
    let filters_v: Vec<Value> = match obj.get("filters") {
        None => vec![],
        Some(Value::Array(a)) => a.clone(),
        Some(_) => return Err(bad("#/filters: Type mismatch. Expected Array.")),
    };
    let goals = sql::load_goals(&st.pool, site.id)
        .await
        .map_err(|e| bad(e.to_string()))?;
    let seg_rows: Vec<(i64, Value)> = pl_db::sqlx::query_as(
        "SELECT id, coalesce(segment_data->'filters', '[]'::jsonb) FROM segments
         WHERE site_id = $1 AND type = 'site'",
    )
    .bind(site.id)
    .fetch_all(&st.pool)
    .await
    .unwrap_or_default();
    let segments: HashMap<i64, Value> = seg_rows.into_iter().collect();
    let ctx = Ctx {
        goals: &goals,
        segments: &segments,
    };
    let mut filters = vec![];
    for f in &filters_v {
        filters.extend(parse_filter(&ctx, f, 0).map_err(bad)?);
    }
    behavioral_ok(&filters, false).map_err(bad)?;

    // order_by
    let mut order_by: Vec<(OrderKey, bool)> = vec![];
    let mut order_echo: Vec<Value> = vec![];
    match obj.get("order_by") {
        None => {
            if let Some(i) = dim_names.iter().position(|d| d.starts_with("time:")) {
                order_by.push((OrderKey::Dim(i), false));
                order_echo.push(json!([dim_names[i], "asc"]));
            }
            order_by.push((OrderKey::Metric(metrics[0]), true));
            order_echo.push(json!([metrics[0].name(), "desc"]));
        }
        Some(Value::Array(entries)) => {
            for e in entries {
                let bad_entry = || bad(format!("Invalid order_by entry '{}'.", i(e)));
                let pair = e
                    .as_array()
                    .filter(|a| a.len() == 2)
                    .ok_or_else(bad_entry)?;
                let (Some(key), Some(dir)) = (pair[0].as_str(), pair[1].as_str()) else {
                    return Err(bad_entry());
                };
                let desc = match dir {
                    "desc" => true,
                    "asc" => false,
                    _ => return Err(bad_entry()),
                };
                let key = if key == "time" {
                    dim_names
                        .iter()
                        .find(|d| d.starts_with("time:"))
                        .cloned()
                        .unwrap_or_else(|| key.to_string())
                } else {
                    key.to_string()
                };
                let k = if let Some(i) = dim_names.iter().position(|d| *d == key) {
                    OrderKey::Dim(i)
                } else if let Some(m) = Metric::parse(&key).ok().filter(|m| metrics.contains(m)) {
                    OrderKey::Metric(m)
                } else {
                    return Err(bad(format!("Invalid order_by entry '{{\"{key}\", :{dir}}}'. Entry is not a queried metric or dimension.")));
                };
                order_by.push((k, desc));
                order_echo.push(json!([key, dir]));
            }
        }
        Some(v) => return Err(bad(format!("Invalid order_by '{}'.", i(v)))),
    }

    // pagination
    let pag = obj
        .get("pagination")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    let limit = pag.get("limit").and_then(Value::as_i64).unwrap_or(10_000);
    let offset = pag.get("offset").and_then(Value::as_i64).unwrap_or(0);
    if !(1..=10_000).contains(&limit) || offset < 0 {
        return Err(bad("#/pagination: Invalid pagination."));
    }

    // QueryBuilder validations
    let goal_dim = dim_names.iter().any(|d| d == "event:goal");
    let goal_filter = filters_on(&filters, &Column::Goal);
    let page_col = Column::Event("pathname");
    let page_dim = dim_names.iter().any(|d| d == "event:page");
    for m in &metrics {
        let name = m.name();
        match m {
            Metric::ConversionRate | Metric::GroupConversionRate if !goal_dim && !goal_filter => {
                return Err(bad(format!(
                    "Metric `{name}` can only be queried with event:goal filters or dimensions."
                )));
            }
            Metric::ScrollDepth if !page_dim && !toplevel_on(&filters, &page_col) => {
                return Err(bad(format!(
                    "Metric `{name}` can only be queried with event:page filters or dimensions."
                )));
            }
            Metric::TimeOnPage if !page_dim && !filters_on(&filters, &page_col) => {
                return Err(bad(format!(
                    "Metric `{name}` can only be queried with event:page filters or dimensions."
                )));
            }
            Metric::ExitRate if dim_names != ["visit:exit_page"] => {
                return Err(bad(format!(
                    "Metric `{name}` requires a `\"visit:exit_page\"` dimension. No other dimensions are allowed."
                )));
            }
            Metric::ExitRate
                if filters
                    .iter()
                    .flat_map(|f| f.leaves(true))
                    .any(|f| f.column.is_event_only()) =>
            {
                return Err(bad(format!(
                    "Metric `{name}` cannot be queried when filtering on event dimensions."
                )));
            }
            Metric::ViewsPerVisit if filters_on(&filters, &page_col) => {
                return Err(bad(format!(
                    "Metric `{name}` cannot be queried with a filter on `event:page`."
                )));
            }
            Metric::ViewsPerVisit if !dim_names.is_empty() => {
                return Err(bad(format!(
                    "Metric `{name}` cannot be queried with `dimensions`."
                )));
            }
            _ => {}
        }
    }
    {
        // TableDecider.validate_no_metrics_dimensions_conflict
        let cols: Vec<(String, Column)> = dim_names
            .iter()
            .filter(|d| !d.starts_with("time:"))
            .filter_map(|d| property(d).ok().map(|(c, _)| (d.clone(), c)))
            .collect();
        let event_dims: Vec<&String> = cols
            .iter()
            .filter(|(_, c)| c.is_event_only())
            .map(|(d, _)| d)
            .collect();
        let session_dims: Vec<&String> = cols
            .iter()
            .filter(|(_, c)| matches!(c, Column::SessionOnly(_)))
            .map(|(d, _)| d)
            .collect();
        let quoted = |v: Vec<&str>| {
            format!(
                "[{}]",
                v.iter()
                    .map(|s| format!("\"{s}\""))
                    .collect::<Vec<_>>()
                    .join(", ")
            )
        };
        let session_ms: Vec<&str> = metrics
            .iter()
            .filter(|m| session_metric(**m))
            .map(|m| m.name())
            .collect();
        let event_ms: Vec<&str> = metrics
            .iter()
            .filter(|m| {
                matches!(
                    m,
                    Metric::Pageviews | Metric::Events | Metric::ScrollDepth | Metric::TimeOnPage
                )
            })
            .map(|m| m.name())
            .collect();
        let only_page = event_dims.len() == 1 && event_dims[0] == "event:page";
        if !only_page && !session_ms.is_empty() && !event_dims.is_empty() {
            let ms: Vec<String> = session_ms.iter().map(|m| format!(":{m}")).collect();
            return Err(bad(format!(
                "Session metric(s) [{}] cannot be queried along with event dimension(s) {}",
                ms.join(", "),
                quoted(event_dims.iter().map(|s| s.as_str()).collect())
            )));
        }
        if !event_ms.is_empty() && !session_dims.is_empty() {
            let ms: Vec<String> = event_ms.iter().map(|m| format!(":{m}")).collect();
            return Err(bad(format!(
                "Event metric(s) [{}] cannot be queried along with session dimension(s) {}",
                ms.join(", "),
                quoted(session_dims.iter().map(|s| s.as_str()).collect())
            )));
        }
    }
    if inc("time_labels") && !dim_names.iter().any(|d| d.starts_with("time:")) {
        return Err(bad(
            "Invalid include.time_labels: requires a time dimension.",
        ));
    }

    let mut q = pl_stats::Query::new(site.id, site.timezone.clone(), range);
    q.filters = filters;
    q.goals = goals;
    q.utc_bounds = utc_bounds;

    // Imports (Query.put_imported_opts)
    let mut meta = Map::new();
    if inc("imports") {
        let (exist, in_range): (bool, bool) = pl_db::sqlx::query_as(
            "SELECT EXISTS (SELECT 1 FROM site_imports WHERE site_id = $1 AND status = 'completed'),
                    EXISTS (SELECT 1 FROM site_imports WHERE site_id = $1 AND status = 'completed'
                            AND start_date <= $3 AND end_date >= $2)",
        )
        .bind(site.id)
        .bind(range.from)
        .bind(range.to)
        .fetch_one(&st.pool)
        .await
        .map_err(|e| bad(e.to_string()))?;
        let reason = if !exist {
            Some("no_imported_data")
        } else if !in_range {
            Some("out_of_range")
        } else {
            sql::imports_skip_reason(&q, &dims)
        };
        q.include_imported = reason.is_none();
        meta.insert("imports_included".into(), json!(q.include_imported));
        if let Some(r) = reason {
            meta.insert("imports_skip_reason".into(), json!(r));
            let warning = match r {
                "unsupported_query" => Some("Imported stats are not included in the results because query parameters are not supported. For more information, see: https://plausible.io/docs/stats-api#filtering-imported-stats"),
                "unsupported_interval" => Some("Imported stats are not included because the time dimension (i.e. the interval) is too short."),
                _ => None,
            };
            if let Some(w) = warning {
                meta.insert("imports_warning".into(), json!(w));
            }
        }
        if q.include_imported && metrics.contains(&Metric::ScrollDepth) {
            let has_sd: bool = pl_db::sqlx::query_scalar(
                "SELECT EXISTS (SELECT 1 FROM site_imports WHERE site_id = $1 AND status = 'completed'
                        AND has_scroll_depth AND start_date <= $3 AND end_date >= $2)",
            )
            .bind(site.id)
            .bind(range.from)
            .bind(range.to)
            .fetch_one(&st.pool)
            .await
            .unwrap_or(false);
            if !has_sd {
                meta.insert(
                    "metric_warnings".into(),
                    json!({"scroll_depth": {"code": "no_imported_scroll_depth", "warning": "No imports with scroll depth data were found"}}),
                );
            }
        }
    }

    let rows = sql::run(
        &st.pool,
        &q,
        &dims,
        &metrics,
        Some(Page {
            order: None,
            limit,
            offset,
            order_by,
        }),
    )
    .await
    .map_err(|e| bad(e.0))?;
    let total_rows = rows
        .first()
        .and_then(|r| r.metrics.get(TOTAL_ROWS))
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let toplevel_scroll_goals = q.filters.iter().any(|f| {
        f.tree.is_none()
            && f.column == Column::Goal
            && q.goals.iter().any(|g| {
                f.values.contains(&g.display_name) && g.kind() == pl_stats::query::GoalKind::Scroll
            })
    });
    let results: Vec<Value> = rows
        .iter()
        .map(|r| {
            let mut goal_is_scroll = false;
            let dvals: Vec<Value> = dim_names
                .iter()
                .zip(&r.dims)
                .map(|(d, v)| {
                    if d == "event:goal" {
                        let name = sql::goal_label(&q, v);
                        goal_is_scroll = q.goals.iter().any(|g| {
                            g.display_name == name && g.kind() == pl_stats::query::GoalKind::Scroll
                        });
                        json!(name)
                    } else if d == "visit:city" {
                        json!(v.parse::<i64>().unwrap_or(0))
                    } else {
                        match (v.is_empty(), blank_label(d)) {
                            (true, Some(b)) => json!(b),
                            _ => json!(v),
                        }
                    }
                })
                .collect();
            let mvals: Vec<Value> = metrics
                .iter()
                .map(|m| {
                    if *m == Metric::Events
                        && (goal_is_scroll || (!goal_dim && toplevel_scroll_goals))
                    {
                        return Value::Null;
                    }
                    r.metrics.get(m.name()).cloned().unwrap_or(Value::Null)
                })
                .collect();
            json!({ "metrics": mvals, "dimensions": dvals })
        })
        .collect();
    if inc("time_labels") {
        let iv = dims
            .iter()
            .find_map(|d| match d {
                Dim::Time(iv) => Some(*iv),
                _ => None,
            })
            .unwrap();
        meta.insert("time_labels".into(), json!(sql::buckets(range, iv, None)));
    }
    if inc("total_rows") {
        meta.insert("total_rows".into(), json!(total_rows));
    }
    // QueryResult: meta keys sorted.
    let meta: Map<String, Value> = {
        let mut kv: Vec<(String, Value)> = meta.into_iter().collect();
        kv.sort_by(|a, b| a.0.cmp(&b.0));
        kv.into_iter().collect()
    };

    let (first, last) = echo_range(st, &site.timezone, &q).await?;
    let include_echo: Map<String, Value> = include
        .into_iter()
        .filter(|(_, v)| v.as_bool() == Some(true))
        .collect();
    let mut query_echo = Map::new();
    query_echo.insert("site_id".into(), json!(site.domain));
    query_echo.insert(
        "metrics".into(),
        json!(metrics.iter().map(|m| m.name()).collect::<Vec<_>>()),
    );
    query_echo.insert("date_range".into(), json!([first, last]));
    query_echo.insert("filters".into(), Value::Array(filters_v));
    query_echo.insert("dimensions".into(), json!(dim_names));
    query_echo.insert("order_by".into(), Value::Array(order_echo));
    query_echo.insert("include".into(), Value::Object(include_echo));
    query_echo.insert(
        "pagination".into(),
        json!({"limit": limit, "offset": offset}),
    );
    Ok(json!({ "results": results, "meta": meta, "query": query_echo }))
}

/// The query's time range as ISO 8601 datetimes in the site's timezone
/// (`QueryResult.to_iso8601/2`).
async fn echo_range(
    st: &AppState,
    tz: &str,
    q: &pl_stats::Query,
) -> Result<(String, String), Response> {
    let (first, last) = match q.utc_bounds {
        Some((a, b)) => (a, b),
        None => {
            let r: (PrimitiveDateTime, PrimitiveDateTime) = pl_db::sqlx::query_as(
                "SELECT $1::date::timestamp AT TIME ZONE $3 AT TIME ZONE 'UTC',
                        ($2::date + 1)::timestamp AT TIME ZONE $3 AT TIME ZONE 'UTC' - interval '1 second'",
            )
            .bind(q.range.from)
            .bind(q.range.to)
            .bind(tz)
            .fetch_one(&st.pool)
            .await
            .map_err(|e| bad(e.to_string()))?;
            r
        }
    };
    let fmt = |t: PrimitiveDateTime| async move {
        let (local, off): (PrimitiveDateTime, i32) = pl_db::sqlx::query_as(
            "SELECT $1::timestamp AT TIME ZONE 'UTC' AT TIME ZONE $2,
                    extract(epoch FROM ($1::timestamp AT TIME ZONE 'UTC' AT TIME ZONE $2) - $1::timestamp)::int",
        )
        .bind(t)
        .bind(tz)
        .fetch_one(&st.pool)
        .await
        .map_err(|e| bad(e.to_string()))?;
        let base = format!(
            "{}T{:02}:{:02}:{:02}",
            local.date(),
            local.hour(),
            local.minute(),
            local.second()
        );
        Ok::<String, Response>(if tz == "Etc/UTC" || tz == "UTC" {
            format!("{base}Z")
        } else {
            let sign = if off < 0 { '-' } else { '+' };
            let a = off.abs();
            format!("{base}{sign}{:02}:{:02}", a / 3600, (a % 3600) / 60)
        })
    };
    Ok((fmt(first).await?, fmt(last).await?))
}

/// `GET /api/docs/query/schema.json`.
pub async fn schema() -> Response {
    let raw = [
        "/static/data/query-api-schema.json",
        "crates/plausible-server/assets/query-api-schema.json",
    ]
    .iter()
    .find_map(|p| std::fs::read_to_string(p).ok())
    .unwrap_or_else(|| "{}".to_string());
    (
        [(axum::http::header::CONTENT_TYPE, "application/json")],
        raw,
    )
        .into_response()
}

/// Parses either a Plausible CE dashboard JSON filter array (`[["is","visit:source",["Google"]]]`)
/// or a v1 semicolon filter string (`visit:source==Google`).
pub(crate) fn parse_dashboard_filters(
    goals: &[Goal],
    segments: &HashMap<i64, Value>,
    raw: &str,
) -> Result<Vec<Filter>, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(vec![]);
    }
    if trimmed.starts_with('[') {
        let arr: Vec<Value> =
            serde_json::from_str(trimmed).map_err(|e| format!("Invalid filters JSON: {e}"))?;
        let ctx = Ctx { goals, segments };
        let mut out = Vec::new();
        for item in &arr {
            out.extend(parse_filter(&ctx, item, 0)?);
        }
        return Ok(out);
    }
    pl_stats::query::parse_filters(trimmed).map_err(|e| e.0)
}

/// `Segment.validate_segment_data/3`: the filters must parse and build a query for the
/// site, and (restricted depth) only be dashboard-compatible: plain filters or
/// `has_not_done`.
pub(crate) fn validate_segment_filters(goals: &[Goal], filters: &[Value]) -> Result<(), String> {
    let segments = HashMap::new();
    let ctx = Ctx {
        goals,
        segments: &segments,
    };
    let mut parsed = vec![];
    for f in filters {
        parsed.extend(parse_filter(&ctx, f, 0)?);
    }
    behavioral_ok(&parsed, false)?;
    for f in filters {
        let a = f.as_array().cloned().unwrap_or_default();
        let op = a.first().and_then(Value::as_str).unwrap_or("");
        let plain = a.len() == 3 && a.get(1).is_some_and(Value::is_string);
        if !(plain || op == "has_not_done") {
            return Err("Invalid filters. Deep filters are not supported.".into());
        }
    }
    Ok(())
}

/// Filters of saved segments `ids` of the site, for the dashboard's `segment==` filter
/// (`Segments.Filters.resolve_segments/2`).
pub(crate) async fn segment_filters(
    pool: &pl_db::sqlx::PgPool,
    site_id: i64,
    ids: &[i64],
    goals: &[Goal],
) -> Result<Vec<Filter>, String> {
    let rows: Vec<(i64, Value)> = pl_db::sqlx::query_as(
        "SELECT id, coalesce(segment_data->'filters', '[]'::jsonb) FROM segments
         WHERE site_id = $1 AND id = ANY($2)",
    )
    .bind(site_id)
    .bind(ids)
    .fetch_all(pool)
    .await
    .map_err(|e| e.to_string())?;
    let segments: HashMap<i64, Value> = rows.into_iter().collect();
    let ctx = Ctx {
        goals,
        segments: &segments,
    };
    parse_filter(&ctx, &json!(["is", "segment", ids]), 0)
}
