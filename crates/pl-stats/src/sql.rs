//! SQL for stats queries on Postgres. Port of `Plausible.Stats.SQL.*` and the table split of
//! `Plausible.Stats.TableDecider`: every query is split into an `events` part and a `sessions`
//! part (plus "smeared" sessions for minute/hour buckets), joined on the dimensions. Special
//! metrics (conversion_rate, percentage, scroll_depth) are computed from extra grouped queries
//! as `SpecialMetrics` does. Every value is a bind parameter.

use std::collections::HashMap;

use serde_json::{json, Map, Value};
use sqlx::{PgPool, Postgres, QueryBuilder, Row};
use time::{Date, Duration, PrimitiveDateTime, Weekday};

use crate::period::DateRange;
use crate::query::{blank_label, property, Column, Filter, Goal, GoalKind, Metric, Query, Tree};
use crate::QueryError;

type Qb<'a> = QueryBuilder<'a, Postgres>;

fn db_err(e: sqlx::Error) -> QueryError {
    QueryError(format!("query failed: {e}"))
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Interval {
    Minute,
    Hour,
    Date,
    Week,
    Month,
}

impl Interval {
    pub fn parse(s: &str) -> Option<Interval> {
        Some(match s {
            "minute" => Interval::Minute,
            "hour" => Interval::Hour,
            "date" | "day" => Interval::Date,
            "week" => Interval::Week,
            "month" => Interval::Month,
            _ => return None,
        })
    }
}

/// A query dimension: a time bucket or a v1 property (`event:page`, `visit:source`, ...).
#[derive(Clone, Debug, PartialEq)]
pub enum Dim {
    Time(Interval),
    Prop(String),
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Part {
    Event,
    Session,
    Either,
}

fn column_part(c: &Column) -> Part {
    match c {
        Column::SessionOnly(_) => Part::Session,
        c if c.is_event_only() => Part::Event,
        _ => Part::Either,
    }
}

fn dim_column(d: &Dim) -> Result<Option<Column>, QueryError> {
    match d {
        Dim::Time(_) => Ok(None),
        Dim::Prop(p) => Ok(Some(property(p)?.0)),
    }
}

// ---------------------------------------------------------------------------------------------
// Time bounds

/// `(first, last)` as SQL expressions yielding naive UTC timestamps.
fn push_first(qb: &mut Qb<'_>, q: &Query) {
    if let Some((first, _)) = q.utc_bounds {
        qb.push("(");
        qb.push_bind(first);
        qb.push("::timestamp)");
        return;
    }
    match q.realtime_minutes {
        Some(m) => {
            qb.push("((now() AT TIME ZONE 'UTC') - make_interval(mins => ");
            qb.push_bind(m as i32);
            qb.push("))");
        }
        None => {
            qb.push("from_timezone((");
            qb.push_bind(q.range.from);
            qb.push("::date)::timestamp, ");
            qb.push_bind(q.timezone.clone());
            qb.push(")");
        }
    }
}

/// Exclusive upper bound.
fn push_end(qb: &mut Qb<'_>, q: &Query) {
    if let Some((_, last)) = q.utc_bounds {
        qb.push("(");
        qb.push_bind(last);
        qb.push("::timestamp + interval '1 second')");
        return;
    }
    match q.realtime_minutes {
        Some(_) => {
            qb.push("((now() AT TIME ZONE 'UTC') + interval '1 second')");
        }
        None => {
            qb.push("from_timezone((");
            qb.push_bind(q.range.to + Duration::days(1));
            qb.push("::date)::timestamp, ");
            qb.push_bind(q.timezone.clone());
            qb.push(")");
        }
    }
}

fn push_event_bounds(qb: &mut Qb<'_>, q: &Query) {
    qb.push(" AND timestamp >= ");
    push_first(qb, q);
    qb.push(" AND timestamp < ");
    push_end(qb, q);
}

/// `WhereBuilder.filter_time_range(:sessions, _)`: sessions active in the range.
fn push_session_bounds(qb: &mut Qb<'_>, q: &Query) {
    qb.push(" AND start >= ");
    push_first(qb, q);
    qb.push(" - interval '7 days' AND timestamp >= ");
    push_first(qb, q);
    qb.push(" AND start < ");
    push_end(qb, q);
}

/// Local (site timezone) time of a naive UTC column.
fn push_local(qb: &mut Qb<'_>, q: &Query, col: &str) {
    qb.push(format!("to_timezone({col}, "));
    qb.push_bind(q.timezone.clone());
    qb.push(")");
}

// ---------------------------------------------------------------------------------------------
// Goals

/// `GoalMatching`: the condition under which an events row completes `g`.
fn push_goal_match(qb: &mut Qb<'_>, g: &Goal) {
    qb.push("(");
    match g.kind() {
        GoalKind::Event => {
            qb.push("name = ");
            qb.push_bind(g.event_name.clone().unwrap_or_default());
        }
        kind => {
            if kind == GoalKind::Scroll {
                qb.push("name = 'engagement' AND scroll_depth BETWEEN ");
                qb.push_bind(g.scroll_threshold);
                qb.push(" AND 100");
            } else {
                qb.push("name = 'pageview'");
            }
            let path = g.page_path.clone().unwrap_or_default();
            if path.contains('*') || path.contains('|') {
                qb.push(" AND pathname ~ ");
                qb.push_bind(crate::query::page_regex(&path));
            } else {
                qb.push(" AND pathname = ");
                qb.push_bind(path);
            }
        }
    }
    for (k, v) in &g.custom_props {
        qb.push(" AND \"meta.value\"[array_position(\"meta.key\", ");
        qb.push_bind(k.clone());
        qb.push(")] = ");
        qb.push_bind(v.clone());
    }
    qb.push(")");
}

/// Goals named by the top-level `event:goal` filters (all goals when there are none), as
/// `preloaded_goals.matching_toplevel_filters`.
fn matching_goals(q: &Query) -> Vec<&Goal> {
    let goal_filters: Vec<&Filter> = q
        .filters
        .iter()
        .filter(|f| f.column == Column::Goal && !f.negate)
        .collect();
    q.goals
        .iter()
        .filter(|g| {
            goal_filters
                .iter()
                .all(|f| f.values.iter().any(|v| v == &g.display_name))
        })
        .collect()
}

fn has_goal_filter(q: &Query) -> bool {
    q.filters.iter().any(|f| f.column == Column::Goal)
}

// ---------------------------------------------------------------------------------------------
// Filters

fn column_sql(c: &Column) -> String {
    match c {
        Column::Event("city_geoname_id") => "city_geoname_id::text".into(),
        // `visit:*_name` (CE's Location names); `location_data` holds CE's location dictionary.
        Column::Event("country_name") => "coalesce(nullif(location_name('country', country_code), ''), country_code)".into(),
        Column::Event("region_name") => "coalesce(nullif(location_name('subdivision', subdivision1_code), ''), subdivision1_code)".into(),
        Column::Event("city_name") => "location_name('city', city_geoname_id::text)".into(),
        Column::Event(c) | Column::SessionOnly(c) => (*c).into(),
        Column::Prop(_) | Column::Goal => unreachable!("handled separately"),
    }
}

fn push_value_expr(qb: &mut Qb<'_>, c: &Column) {
    match c {
        Column::Prop(k) => {
            qb.push("coalesce(\"meta.value\"[array_position(\"meta.key\", ");
            qb.push_bind(k.clone());
            qb.push(")], '')");
        }
        c => {
            qb.push(column_sql(c));
        }
    }
}

/// Which table a filter is rendered against.
#[derive(Clone, Copy, PartialEq, Eq)]
enum On {
    Events,
    Sessions,
}

/// ` AND <filter>`.
fn push_filter(qb: &mut Qb<'_>, q: &Query, f: &Filter, on: On) {
    qb.push(" AND ");
    push_filter_expr(qb, q, f, on);
}

/// A filter as a boolean SQL expression on `on`. Leaves whose column lives only on the other
/// table become `session_id IN (...)` subqueries; `has_done` always looks at events.
fn push_filter_expr(qb: &mut Qb<'_>, q: &Query, f: &Filter, on: On) {
    if f.negate {
        qb.push("NOT coalesce((");
    } else {
        qb.push("(");
    }
    match f.tree.as_deref() {
        Some(Tree::And(fs) | Tree::Or(fs)) => {
            let sep = if matches!(f.tree.as_deref(), Some(Tree::Or(_))) {
                " OR "
            } else {
                " AND "
            };
            for (i, c) in fs.iter().enumerate() {
                if i > 0 {
                    qb.push(sep);
                }
                push_filter_expr(qb, q, c, on);
            }
        }
        Some(Tree::HasDone(fs)) => {
            qb.push("session_id IN (SELECT session_id FROM events_v2_raw WHERE site_id = ");
            qb.push_bind(q.site_id);
            push_event_bounds(qb, q);
            for c in fs {
                push_filter(qb, q, c, On::Events);
            }
            qb.push(")");
        }
        None => {
            let elsewhere = match on {
                On::Events => matches!(f.column, Column::SessionOnly(_)),
                On::Sessions => f.column.is_event_only(),
            };
            if elsewhere {
                let (table, other) = match on {
                    On::Events => ("sessions_v2_raw", On::Sessions),
                    On::Sessions => ("events_v2_raw", On::Events),
                };
                qb.push(format!(
                    "session_id IN (SELECT session_id FROM {table} WHERE site_id = "
                ));
                qb.push_bind(q.site_id);
                match other {
                    On::Events => push_event_bounds(qb, q),
                    On::Sessions => push_session_bounds(qb, q),
                }
                qb.push(" AND ");
                push_leaf(qb, q, f);
                qb.push(")");
            } else {
                push_leaf(qb, q, f);
            }
        }
    }
    qb.push(if f.negate { "), false)" } else { ")" });
}

fn push_leaf(qb: &mut Qb<'_>, q: &Query, f: &Filter) {
    if f.column == Column::Goal {
        let goals: Vec<&Goal> = q
            .goals
            .iter()
            .filter(|g| f.values.iter().any(|v| v == &g.display_name))
            .collect();
        if goals.is_empty() {
            qb.push("false");
        }
        for (i, g) in goals.iter().enumerate() {
            if i > 0 {
                qb.push(" OR ");
            }
            push_goal_match(qb, g);
        }
    } else if let Some(re) = &f.regex {
        push_value_expr(qb, &f.column);
        qb.push(if f.ci { " ~* " } else { " ~ " });
        qb.push_bind(re.clone());
    } else if f.ci {
        qb.push("lower(");
        push_value_expr(qb, &f.column);
        qb.push(") = ANY(");
        qb.push_bind(
            f.values
                .iter()
                .map(|v| v.to_lowercase())
                .collect::<Vec<_>>(),
        );
        qb.push(")");
    } else {
        push_value_expr(qb, &f.column);
        qb.push(" = ANY(");
        qb.push_bind(f.values.clone());
        qb.push(")");
        if let Column::Prop(k) = &f.column {
            if f.values.iter().any(|v| v == "(none)") {
                qb.push(" OR NOT coalesce(");
                qb.push_bind(k.clone());
                qb.push(" = ANY(\"meta.key\"), false)");
            }
        }
    }
}

/// `FROM events WHERE ...`; session-only filters go through a sessions subquery.
fn push_events_where(qb: &mut Qb<'_>, q: &Query, include_engagement: bool) {
    qb.push(" WHERE site_id = ");
    qb.push_bind(q.site_id);
    if !include_engagement && !has_goal_filter(q) {
        qb.push(" AND name <> 'engagement'");
    }
    push_event_bounds(qb, q);
    let (session_only, event): (Vec<&Filter>, Vec<&Filter>) = q
        .filters
        .iter()
        .partition(|f| f.tree.is_none() && matches!(f.column, Column::SessionOnly(_)));
    for f in event {
        push_filter(qb, q, f, On::Events);
    }
    if !session_only.is_empty() {
        qb.push(" AND session_id IN (SELECT session_id FROM sessions_v2_raw WHERE site_id = ");
        qb.push_bind(q.site_id);
        push_session_bounds(qb, q);
        for f in session_only {
            push_filter(qb, q, f, On::Sessions);
        }
        qb.push(")");
    }
}

/// `FROM sessions_v2_raw WHERE ...`; event-only filters go through an events subquery.
fn push_sessions_where(qb: &mut Qb<'_>, q: &Query) {
    qb.push(" WHERE site_id = ");
    qb.push_bind(q.site_id);
    push_session_bounds(qb, q);
    let (event_only, session): (Vec<&Filter>, Vec<&Filter>) = q
        .filters
        .iter()
        .partition(|f| f.tree.is_none() && f.column.is_event_only());
    for f in session {
        push_filter(qb, q, f, On::Sessions);
    }
    if !event_only.is_empty() {
        qb.push(" AND session_id IN (SELECT session_id FROM events_v2_raw WHERE site_id = ");
        qb.push_bind(q.site_id);
        push_event_bounds(qb, q);
        for f in event_only {
            push_filter(qb, q, f, On::Events);
        }
        qb.push(")");
    }
}

// ---------------------------------------------------------------------------------------------
// Dimension expressions

#[derive(Clone, Copy, PartialEq, Eq)]
enum Table {
    Events,
    Sessions,
    SessionsSmeared,
}

fn push_time_dim(qb: &mut Qb<'_>, q: &Query, iv: Interval, table: Table) {
    // Sessions are bucketed by their last event, clamped to the range end (Expression.ex).
    let local = |qb: &mut Qb<'_>| match table {
        Table::Events => push_local(qb, q, "timestamp"),
        Table::Sessions => {
            qb.push("((least(timestamp, ");
            push_end(qb, q);
            qb.push(" - interval '1 second')) AT TIME ZONE 'UTC' AT TIME ZONE ");
            qb.push_bind(q.timezone.clone());
            qb.push(")");
        }
        Table::SessionsSmeared => {
            qb.push("slot");
        }
    };
    match iv {
        Interval::Minute => {
            qb.push("to_char(date_trunc('minute', ");
            local(qb);
            qb.push("), 'YYYY-MM-DD HH24:MI:SS')");
        }
        Interval::Hour => {
            qb.push("to_char(date_trunc('hour', ");
            local(qb);
            qb.push("), 'YYYY-MM-DD HH24:MI:SS')");
        }
        Interval::Date => {
            qb.push("to_char(");
            local(qb);
            qb.push(", 'YYYY-MM-DD')");
        }
        Interval::Week => {
            qb.push("to_char(greatest(date_trunc('week', ");
            local(qb);
            qb.push(")::date, ");
            qb.push_bind(q.range.from);
            qb.push("::date), 'YYYY-MM-DD')");
        }
        Interval::Month => {
            qb.push("to_char(date_trunc('month', ");
            local(qb);
            qb.push("), 'YYYY-MM-DD')");
        }
    }
}

fn push_dim(qb: &mut Qb<'_>, q: &Query, d: &Dim, table: Table) -> Result<(), QueryError> {
    match d {
        Dim::Time(iv) => push_time_dim(qb, q, *iv, table),
        Dim::Prop(p) => {
            let (col, _) = property(p)?;
            match (&col, table) {
                (Column::Goal, Table::Events) => {
                    qb.push("g.idx::text");
                }
                (Column::Prop(_), Table::Events) => push_value_expr(qb, &col),
                (Column::Event("pathname"), Table::Sessions) => {
                    // Optimizer.split_sessions_query: session metrics per page use the entry page.
                    qb.push("entry_page");
                }
                (Column::Event("name") | Column::Prop(_) | Column::Goal, _) => {
                    return Err(QueryError(format!(
                        "Session metric(s) cannot be queried along with event dimension(s) [\"{p}\"]"
                    )))
                }
                (Column::SessionOnly(_), Table::Events) => {
                    return Err(QueryError(format!(
                        "Event metric(s) cannot be queried along with session dimension(s) [\"{p}\"]"
                    )))
                }
                (c, _) => {
                    qb.push(column_sql(c));
                }
            }
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------------------------
// Core

/// One result row: dimension values (raw, before labels) and metric values.
#[derive(Debug, Clone, Default)]
pub struct ResultRow {
    pub dims: Vec<String>,
    pub metrics: HashMap<&'static str, Value>,
}

#[derive(Default)]
struct Split {
    events: Vec<Metric>,
    sessions: Vec<Metric>,
    smeared: Vec<Metric>,
}

/// `TableDecider.metric_split/2` (with `legacy_breakdown: true`).
fn metric_split(q: &Query, dims: &[Dim], base: &[Metric]) -> Result<Split, QueryError> {
    let minute = dims.contains(&Dim::Time(Interval::Minute));
    let goal_filter = has_goal_filter(q);
    let mut m_event = vec![];
    let mut m_session = vec![];
    let mut m_either = vec![];
    for &m in base {
        let part = match m {
            Metric::Visitors | Metric::Visits if minute && !goal_filter => Part::Session,
            Metric::Visitors | Metric::Visits | Metric::Pageviews | Metric::Events => Part::Either,
            Metric::TimeOnPage => Part::Event,
            Metric::BounceRate | Metric::VisitDuration | Metric::ViewsPerVisit => Part::Session,
            _ => continue,
        };
        match part {
            Part::Event => m_event.push(m),
            Part::Session => m_session.push(m),
            Part::Either => m_either.push(m),
        }
    }
    let parts = |cols: Vec<Column>| -> (bool, bool) {
        (
            cols.iter().any(|c| column_part(c) == Part::Event),
            cols.iter().any(|c| column_part(c) == Part::Session),
        )
    };
    let (f_event, f_session) = parts(
        q.filters
            .iter()
            .flat_map(|f| f.leaves(false))
            .map(|f| f.column.clone())
            .collect(),
    );
    let mut dim_cols = vec![];
    for d in dims {
        if let Some(c) = dim_column(d)? {
            dim_cols.push(c);
        }
    }
    let (d_event, d_session) = parts(dim_cols);
    let all = |a: &[Metric], b: &[Metric]| [a, b].concat();
    let mut split = Split::default();
    if m_event.is_empty() && !f_event && !d_event {
        split.sessions = all(&m_session, &m_either);
    } else if m_session.is_empty() && !f_session && !d_session {
        split.events = all(&m_event, &m_either);
    } else if m_event.is_empty() && !d_event {
        split.sessions = all(&m_session, &m_either);
    } else if m_session.is_empty() && !d_session {
        split.events = all(&m_event, &m_either);
    } else {
        split.events = all(&m_event, &m_either);
        split.sessions = m_session;
    }
    let smear = dims
        .iter()
        .any(|d| matches!(d, Dim::Time(Interval::Minute | Interval::Hour)))
        && !goal_filter;
    if smear {
        let (s, rest): (Vec<Metric>, Vec<Metric>) = split
            .sessions
            .iter()
            .partition(|m| matches!(m, Metric::Visitors | Metric::Visits));
        split.smeared = s;
        split.sessions = rest;
    }
    Ok(split)
}

/// Summable components of a metric. Ratio metrics are computed from these in the final
/// SELECT, so native and imported rows can be added together first
/// (`Imported.SQL.Expression.joined_metric/2`).
fn comps(m: Metric) -> &'static [&'static str] {
    match m {
        Metric::Visitors => &["visitors"],
        Metric::Visits => &["visits"],
        Metric::Pageviews => &["pageviews"],
        Metric::Events => &["events"],
        Metric::BounceRate => &["br_b", "br_v"],
        Metric::VisitDuration => &["vd_sum", "vd_v"],
        Metric::ViewsPerVisit => &["vpv_pv", "vpv_v"],
        Metric::TimeOnPage => &["top_sum", "top_v"],
        _ => &[],
    }
}

/// Native SQL for one component on `table`.
fn push_native_comp(qb: &mut Qb<'_>, q: &Query, table: Table, comp: &str) {
    let page_filters: Vec<Filter> = q
        .filters
        .iter()
        .filter(|f| f.tree.is_none() && f.column == Column::Event("pathname"))
        .map(|f| Filter {
            column: Column::SessionOnly("entry_page"),
            ..f.clone()
        })
        .collect();
    // `session_metric(:bounce_rate, _)`: with a page filter only sessions that entered on
    // a filtered page count.
    let entry_cond = |qb: &mut Qb<'_>| {
        qb.push("true");
        for f in &page_filters {
            push_filter(qb, q, f, On::Sessions);
        }
    };
    let sql = match (table, comp) {
        (Table::Events, "visitors") => "count(DISTINCT user_id)",
        (Table::Events, "visits") => "count(DISTINCT session_id)",
        (Table::Events, "pageviews") => "count(*) FILTER (WHERE name = 'pageview')",
        (Table::Events, "events") => "count(*) FILTER (WHERE name <> 'engagement')",
        (Table::Events, "top_sum") => {
            "coalesce(sum(engagement_time) FILTER (WHERE name = 'engagement'), 0) / 1000.0"
        }
        (Table::Events, "top_v") => "count(DISTINCT session_id) FILTER (WHERE name = 'engagement')",
        (_, "visitors") => "count(DISTINCT user_id)",
        (Table::SessionsSmeared, "visits") => "count(DISTINCT session_id)",
        (_, "visits") | (_, "vd_v") | (_, "vpv_v") => "count(*)",
        (_, "pageviews") | (_, "vpv_pv") => "coalesce(sum(pageviews), 0)",
        (_, "events") => "coalesce(sum(events), 0)",
        (_, "vd_sum") => "coalesce(sum(duration), 0)",
        (_, "br_b") => {
            qb.push("(count(*) FILTER (WHERE is_bounce = 1 AND ");
            entry_cond(qb);
            qb.push("))::float8");
            return;
        }
        (_, "br_v") => {
            qb.push("(count(*) FILTER (WHERE ");
            entry_cond(qb);
            qb.push("))::float8");
            return;
        }
        _ => "0",
    };
    qb.push(format!("({sql})::float8"));
}

/// Builds `SELECT d0, d1, ..., components FROM <table> ... GROUP BY dims`.
fn push_part(
    qb: &mut Qb<'_>,
    q: &Query,
    dims: &[Dim],
    metrics: &[Metric],
    table: Table,
) -> Result<(), QueryError> {
    qb.push("SELECT ");
    for (i, d) in dims.iter().enumerate() {
        push_dim(qb, q, d, table)?;
        qb.push(format!(" AS d{i}, "));
    }
    for m in metrics {
        for c in comps(*m) {
            push_native_comp(qb, q, table, c);
            qb.push(format!(" AS {c}, "));
        }
    }
    qb.push("1 AS _one");
    match table {
        Table::Events => {
            qb.push(" FROM events_v2_raw");
            let goal_dim = dims
                .iter()
                .any(|d| matches!(d, Dim::Prop(p) if p == "event:goal"));
            if goal_dim {
                let goals = matching_goals(q);
                qb.push(" CROSS JOIN LATERAL unnest(ARRAY[NULL::int");
                for (i, g) in goals.iter().enumerate() {
                    qb.push(", CASE WHEN ");
                    push_goal_match(qb, g);
                    qb.push(format!(" THEN {} END", i + 1));
                }
                qb.push("]) AS g(idx)");
            }
            push_events_where(qb, q, metrics.contains(&Metric::TimeOnPage) || goal_dim);
            if goal_dim {
                qb.push(" AND g.idx IS NOT NULL");
            }
        }
        Table::Sessions => {
            qb.push(" FROM sessions_v2_raw");
            push_sessions_where(qb, q);
        }
        Table::SessionsSmeared => {
            let trunc = if dims.contains(&Dim::Time(Interval::Minute)) {
                "minute"
            } else {
                "hour"
            };
            qb.push(format!(
                " FROM sessions_v2_raw CROSS JOIN LATERAL generate_series(date_trunc('{trunc}', to_timezone("
            ));
            qb.push("greatest(start, ");
            push_first(qb, q);
            qb.push("), ");
            qb.push_bind(q.timezone.clone());
            qb.push(format!(")), date_trunc('{trunc}', to_timezone("));
            qb.push("least(timestamp, ");
            push_end(qb, q);
            qb.push(" - interval '1 second'), ");
            qb.push_bind(q.timezone.clone());
            qb.push(format!(")), interval '1 {trunc}') AS slot"));
            push_sessions_where(qb, q);
        }
    }
    push_group_by(qb, dims.len());
    Ok(())
}

fn push_group_by(qb: &mut Qb<'_>, n: usize) {
    if n > 0 {
        qb.push(" GROUP BY ");
        qb.push(
            (0..n)
                .map(|i| format!("d{i}"))
                .collect::<Vec<_>>()
                .join(", "),
        );
    }
}

// ---------------------------------------------------------------------------------------------
// Imported data (`Plausible.Stats.Imported`)

/// Which imported table(s) answer a query (`Imported.Base.decide_tables/1`).
#[derive(Clone, Debug, PartialEq)]
enum ImportPlan {
    Table(&'static str),
    /// `event:goal` breakdown: event goals from imported_custom_events, page goals from
    /// imported_pages.
    Goals,
}

/// Imported table and column for a property column.
fn imported_column(c: &Column) -> Option<(&'static str, &'static str)> {
    Some(match c {
        Column::Event("referrer_source") => ("imported_sources", "source"),
        Column::Event("acquisition_channel") => ("imported_sources", "channel"),
        Column::Event("referrer") => ("imported_sources", "referrer"),
        Column::Event("utm_source") => ("imported_sources", "utm_source"),
        Column::Event("utm_medium") => ("imported_sources", "utm_medium"),
        Column::Event("utm_campaign") => ("imported_sources", "utm_campaign"),
        Column::Event("utm_content") => ("imported_sources", "utm_content"),
        Column::Event("utm_term") => ("imported_sources", "utm_term"),
        Column::SessionOnly("entry_page") => ("imported_entry_pages", "entry_page"),
        Column::SessionOnly("exit_page") => ("imported_exit_pages", "exit_page"),
        Column::Event("country_code") => ("imported_locations", "country"),
        Column::Event("subdivision1_code") => ("imported_locations", "region"),
        Column::Event("city_geoname_id") => ("imported_locations", "city::text"),
        Column::Event("screen_size") => ("imported_devices", "device"),
        Column::Event("browser") => ("imported_browsers", "browser"),
        Column::Event("browser_version") => ("imported_browsers", "browser_version"),
        Column::Event("operating_system") => ("imported_operating_systems", "operating_system"),
        Column::Event("operating_system_version") => {
            ("imported_operating_systems", "operating_system_version")
        }
        Column::Event("pathname") => ("imported_pages", "page"),
        Column::Event("hostname") => ("imported_pages", "hostname"),
        Column::Event("name") => ("imported_custom_events", "name"),
        _ => return None,
    })
}

fn goal_import_table(g: &Goal) -> Option<&'static str> {
    if !g.custom_props.is_empty() {
        return None;
    }
    match g.kind() {
        GoalKind::Event => Some("imported_custom_events"),
        GoalKind::Page => Some("imported_pages"),
        GoalKind::Scroll => None,
    }
}

fn import_plan(q: &Query, dims: &[Dim]) -> Option<ImportPlan> {
    if !q.include_imported || q.realtime_minutes.is_some() || q.utc_bounds.is_some() {
        return None;
    }
    // Logical trees, behavioral and case-insensitive filters have no imported equivalent here.
    if q.filters.iter().any(|f| f.tree.is_some() || f.ci) {
        return None;
    }
    if dims
        .iter()
        .any(|d| matches!(d, Dim::Time(Interval::Hour | Interval::Minute)))
    {
        return None;
    }
    let goal_dim = dims
        .iter()
        .any(|d| matches!(d, Dim::Prop(p) if p == "event:goal"));
    if goal_dim {
        let only_goal_filters = q.filters.iter().all(|f| f.column == Column::Goal);
        let one_dim = dims.iter().filter(|d| matches!(d, Dim::Prop(_))).count() == 1;
        return (only_goal_filters && one_dim).then_some(ImportPlan::Goals);
    }
    let mut tables: Vec<Option<&'static str>> = vec![];
    for d in dims {
        if let Some(c) = dim_column(d).ok()? {
            tables.push(imported_column(&c).map(|t| t.0));
        }
    }
    for f in &q.filters {
        if f.column == Column::Goal {
            for g in q
                .goals
                .iter()
                .filter(|g| f.values.contains(&g.display_name))
            {
                tables.push(goal_import_table(g));
            }
        } else {
            tables.push(imported_column(&f.column).map(|t| t.0));
        }
    }
    tables.sort();
    tables.dedup();
    match tables.as_slice() {
        [] => Some(ImportPlan::Table("imported_visitors")),
        [Some(t)] => Some(ImportPlan::Table(t)),
        _ => None,
    }
}

/// Imported SQL for one component, summed over rows of `table`
/// (`Imported.SQL.Expression.select_metric/3`).
fn imported_comp_sql(table: &str, comp: &str) -> &'static str {
    let custom = table == "imported_custom_events";
    let pages = table == "imported_pages";
    let visits_col = match table {
        "imported_exit_pages" => "exits",
        "imported_entry_pages" => "entrances",
        _ => "visits",
    };
    match comp {
        "visitors" => "visitors",
        "visits" | "br_v" | "vd_v" | "vpv_v" if custom => "0",
        "br_b" | "br_v" | "vd_sum" | "vd_v" | "vpv_pv" | "vpv_v" if pages => "0",
        "visits" | "br_v" | "vd_v" | "vpv_v" => match visits_col {
            "exits" => "exits",
            "entrances" => "entrances",
            _ => "visits",
        },
        "pageviews" | "vpv_pv" if custom => "0",
        "pageviews" | "vpv_pv" => "pageviews",
        "events" if custom => "events",
        "events" => "pageviews",
        "br_b" => "bounces",
        "vd_sum" => "visit_duration",
        "top_sum" if pages => "total_time_on_page",
        "top_v" if pages => "total_time_on_page_visits",
        "sd_sum" if pages => "total_scroll_depth",
        "sd_v" if pages => "total_scroll_depth_visits",
        _ => "0",
    }
}

fn push_imported_where(qb: &mut Qb<'_>, q: &Query, table: &str) {
    qb.push(" WHERE i.site_id = ");
    qb.push_bind(q.site_id);
    qb.push(" AND i.import_id IN (SELECT id FROM site_imports WHERE site_id = ");
    qb.push_bind(q.site_id);
    qb.push(" AND status = 'completed' UNION ALL SELECT 0 WHERE EXISTS (SELECT 1 FROM site_imports WHERE site_id = ");
    qb.push_bind(q.site_id);
    qb.push(" AND status = 'completed' AND legacy))");
    qb.push(" AND i.date >= ");
    qb.push_bind(q.range.from);
    qb.push(" AND i.date <= ");
    qb.push_bind(q.range.to);
    for f in &q.filters {
        if f.column == Column::Goal {
            let goals: Vec<&Goal> = q
                .goals
                .iter()
                .filter(|g| f.values.contains(&g.display_name))
                .filter(|g| goal_import_table(g) == Some(table))
                .collect();
            qb.push(if f.negate { " AND NOT (" } else { " AND (" });
            if goals.is_empty() {
                qb.push("false");
            }
            for (i, g) in goals.iter().enumerate() {
                if i > 0 {
                    qb.push(" OR ");
                }
                push_imported_goal_match(qb, g);
            }
            qb.push(")");
            continue;
        }
        let Some((_, col)) = imported_column(&f.column) else {
            continue;
        };
        qb.push(if f.negate {
            " AND NOT coalesce(("
        } else {
            " AND ("
        });
        qb.push(format!("i.{col}"));
        if let Some(re) = &f.regex {
            qb.push(" ~ ");
            qb.push_bind(re.clone());
        } else {
            qb.push(" = ANY(");
            qb.push_bind(f.values.clone());
            qb.push(")");
        }
        qb.push(if f.negate { "), false)" } else { ")" });
    }
}

fn push_imported_goal_match(qb: &mut Qb<'_>, g: &Goal) {
    match g.kind() {
        GoalKind::Event => {
            qb.push("i.name = ");
            qb.push_bind(g.event_name.clone().unwrap_or_default());
        }
        _ => {
            qb.push("i.page ~ ");
            qb.push_bind(crate::query::page_regex(
                g.page_path.as_deref().unwrap_or_default(),
            ));
        }
    }
}

fn push_imported_dim(qb: &mut Qb<'_>, q: &Query, d: &Dim) {
    match d {
        Dim::Time(Interval::Date) => {
            qb.push("to_char(i.date, 'YYYY-MM-DD')");
        }
        Dim::Time(Interval::Month) => {
            qb.push("to_char(date_trunc('month', i.date), 'YYYY-MM-DD')");
        }
        Dim::Time(_) => {
            qb.push("to_char(greatest(date_trunc('week', i.date)::date, ");
            qb.push_bind(q.range.from);
            qb.push("::date), 'YYYY-MM-DD')");
        }
        Dim::Prop(p) => {
            let col = property(p)
                .ok()
                .and_then(|(c, _)| imported_column(&c))
                .map(|t| t.1)
                .unwrap_or("''");
            qb.push(format!("(i.{col})::text"));
        }
    }
}

/// The `imp` part: imported rows grouped by the same dimensions, with the same components.
fn push_imported_part(
    qb: &mut Qb<'_>,
    q: &Query,
    dims: &[Dim],
    comp_names: &[&str],
    plan: &ImportPlan,
) {
    let wants_pageviews = comp_names
        .iter()
        .any(|c| *c == "pageviews" || *c == "vpv_pv");
    match plan {
        ImportPlan::Table(table) => {
            qb.push("SELECT ");
            for (i, d) in dims.iter().enumerate() {
                push_imported_dim(qb, q, d);
                qb.push(format!(" AS d{i}, "));
            }
            for c in comp_names {
                qb.push(format!(
                    "coalesce(sum(i.{}), 0)::float8 AS {c}, ",
                    imported_comp_sql(table, c)
                ));
            }
            qb.push(format!("1 AS _one FROM {table} i"));
            push_imported_where(qb, q, table);
            qb.push(" AND i.visitors > 0");
            if wants_pageviews && *table != "imported_custom_events" {
                qb.push(" AND i.pageviews > 0");
            }
            for (i, d) in dims.iter().enumerate() {
                // `filter_group_values/2`: no blank rows for these dimensions.
                if let Dim::Prop(p) = d {
                    let skip = match p.as_str() {
                        "visit:utm_source" | "visit:utm_medium" | "visit:utm_campaign"
                        | "visit:utm_content" | "visit:utm_term" | "visit:region" => Some("''"),
                        "visit:city" => Some("'0'"),
                        "visit:country" => Some("'ZZ'"),
                        _ => None,
                    };
                    if let Some(v) = skip {
                        qb.push(" AND ");
                        push_imported_dim(qb, q, &dims[i]);
                        qb.push(format!(" <> {v}"));
                    }
                }
            }
            push_group_by(qb, dims.len());
        }
        ImportPlan::Goals => {
            let goals = matching_goals(q);
            qb.push("SELECT d0, ");
            for c in comp_names {
                qb.push(format!("coalesce(sum({c}), 0)::float8 AS {c}, "));
            }
            qb.push("1 AS _one FROM (");
            let mut first = true;
            for table in ["imported_custom_events", "imported_pages"] {
                for (idx, g) in goals.iter().enumerate() {
                    if goal_import_table(g) != Some(table) {
                        continue;
                    }
                    if !first {
                        qb.push(" UNION ALL ");
                    }
                    first = false;
                    qb.push(format!("SELECT '{}' AS d0", idx + 1));
                    for c in comp_names {
                        qb.push(format!(", i.{} AS {c}", imported_comp_sql(table, c)));
                    }
                    qb.push(format!(" FROM {table} i"));
                    push_imported_where(qb, q, table);
                    qb.push(" AND i.visitors > 0 AND ");
                    push_imported_goal_match(qb, g);
                }
            }
            if first {
                qb.push("SELECT NULL::text AS d0");
                for c in comp_names {
                    qb.push(format!(", 0 AS {c}"));
                }
                qb.push(" WHERE false");
            }
            qb.push(") x GROUP BY d0");
        }
    }
}

/// Final metric expression over the joined parts.
fn push_final_metric(qb: &mut Qb<'_>, m: Metric, part: usize, imported: bool) {
    let n = |c: &str| {
        if imported {
            format!("(coalesce(p{part}.{c}, 0) + coalesce(imp.{c}, 0))")
        } else {
            format!("coalesce(p{part}.{c}, 0)")
        }
    };
    let sql = match m {
        Metric::Visitors | Metric::Visits | Metric::Pageviews | Metric::Events => {
            format!("({})::bigint", n(comps(m)[0]))
        }
        Metric::BounceRate => format!(
            "coalesce(round(100 * {} / nullif({}, 0)), 0)::bigint",
            n("br_b"),
            n("br_v")
        ),
        Metric::VisitDuration => format!(
            "coalesce(round({} / nullif({}, 0)), 0)::bigint",
            n("vd_sum"),
            n("vd_v")
        ),
        Metric::ViewsPerVisit => format!(
            "coalesce(round(({} / nullif({}, 0))::numeric, 2), 0)::float8",
            n("vpv_pv"),
            n("vpv_v")
        ),
        Metric::TimeOnPage => format!(
            "round({} / nullif({}, 0))::bigint",
            n("top_sum"),
            n("top_v")
        ),
        _ => "NULL".to_string(),
    };
    qb.push(format!("{sql} AS {}, ", m.name()));
}

/// Ordering and pagination for `run`.
#[derive(Clone, Debug)]
pub struct Page {
    /// v1: order by this metric descending, then dimensions ascending.
    pub order: Option<Metric>,
    pub limit: i64,
    pub offset: i64,
    /// v2 `order_by`; when set it replaces `order`. `true` = descending.
    pub order_by: Vec<(OrderKey, bool)>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OrderKey {
    Metric(Metric),
    /// Index into the dimensions.
    Dim(usize),
}

/// Key under which `run` reports the row count before pagination, in each row's metrics.
pub const TOTAL_ROWS: &str = "_total_rows";

/// Base metrics (no special metrics) for the dimensions, in one SQL statement, with
/// imported data added when the query includes it and the imported schema supports it.
async fn run_base(
    pool: &PgPool,
    q: &Query,
    dims: &[Dim],
    metrics: &[Metric],
    page: Option<Page>,
) -> Result<Vec<ResultRow>, QueryError> {
    let split = metric_split(q, dims, metrics)?;
    let mut parts: Vec<(Table, Vec<Metric>)> = vec![];
    if !split.events.is_empty() {
        parts.push((Table::Events, split.events));
    }
    if !split.sessions.is_empty() {
        parts.push((Table::Sessions, split.sessions));
    }
    if !split.smeared.is_empty() {
        parts.push((Table::SessionsSmeared, split.smeared));
    }
    if parts.is_empty() {
        // Only special metrics: drive rows from visitors on events.
        parts.push((Table::Events, vec![Metric::Visitors]));
    }
    let plan = import_plan(q, dims);
    let event_dims = dims.iter().any(|d| {
        dim_column(d)
            .ok()
            .flatten()
            .is_some_and(|c| column_part(&c) == Part::Event)
    });
    let mut qb = Qb::new("WITH ");
    for (i, (table, ms)) in parts.iter().enumerate() {
        if i > 0 {
            qb.push(", ");
        }
        qb.push(format!("p{i} AS ("));
        push_part(&mut qb, q, dims, ms, *table)?;
        qb.push(")");
    }
    if let Some(plan) = &plan {
        let names: Vec<&str> = parts
            .iter()
            .flat_map(|(_, ms)| ms.iter().flat_map(|m| comps(*m).iter().copied()))
            .collect();
        qb.push(", imp AS (");
        push_imported_part(&mut qb, q, dims, &names, plan);
        qb.push(")");
    }
    qb.push(" SELECT ");
    let dcols: Vec<String> = (0..dims.len()).map(|i| format!("d{i}")).collect();
    for c in &dcols {
        qb.push(format!("{c}, "));
    }
    let mut all_metrics = vec![];
    for (i, (_, ms)) in parts.iter().enumerate() {
        for m in ms {
            all_metrics.push(*m);
            push_final_metric(&mut qb, *m, i, plan.is_some());
        }
    }
    if page.is_some() {
        qb.push(format!("count(*) OVER () AS {TOTAL_ROWS}, "));
    }
    qb.push("1 AS _one FROM p0");
    for i in 1..parts.len() {
        // Event dimensions drive the rows (pages without pageviews don't show up for their
        // entries alone); otherwise either side may have the row.
        let join = if event_dims { "LEFT" } else { "FULL" };
        if dcols.is_empty() {
            qb.push(format!(" CROSS JOIN p{i}"));
        } else {
            qb.push(format!(" {join} JOIN p{i} USING ({})", dcols.join(", ")));
        }
    }
    if plan.is_some() {
        if dcols.is_empty() {
            qb.push(" CROSS JOIN imp");
        } else {
            qb.push(format!(" FULL JOIN imp USING ({})", dcols.join(", ")));
        }
    }
    if let Some(p) = &page {
        qb.push(" ORDER BY ");
        if p.order_by.is_empty() {
            let order = p
                .order
                .filter(|m| all_metrics.contains(m))
                .or_else(|| all_metrics.first().copied());
            if let Some(m) = order {
                qb.push(format!("{} DESC NULLS LAST, ", m.name()));
            }
        }
        for (k, desc) in &p.order_by {
            let dir = if *desc {
                "DESC NULLS LAST"
            } else {
                "ASC NULLS FIRST"
            };
            match k {
                OrderKey::Metric(m) if all_metrics.contains(m) => {
                    qb.push(format!("{} {dir}, ", m.name()));
                }
                OrderKey::Dim(i) if *i < dcols.len() => {
                    qb.push(format!("d{i} {dir}, "));
                }
                _ => {}
            }
        }
        qb.push(if dcols.is_empty() {
            "1".to_string()
        } else {
            dcols.join(" ASC, ") + " ASC"
        });
        qb.push(" LIMIT ");
        qb.push_bind(p.limit);
        qb.push(" OFFSET ");
        qb.push_bind(p.offset);
    }
    let rows = qb.build().fetch_all(pool).await.map_err(db_err)?;
    Ok(rows
        .iter()
        .map(|row| {
            let dims = (0..dims.len())
                .map(|i| {
                    row.try_get::<Option<String>, _>(i)
                        .ok()
                        .flatten()
                        .unwrap_or_default()
                })
                .collect();
            let mut metrics = HashMap::new();
            for m in &all_metrics {
                let v = match m {
                    Metric::ViewsPerVisit => row
                        .try_get::<Option<f64>, _>(m.name())
                        .ok()
                        .flatten()
                        .map(Value::from)
                        .unwrap_or(json!(0.0)),
                    Metric::TimeOnPage => row
                        .try_get::<Option<i64>, _>(m.name())
                        .ok()
                        .flatten()
                        .map(Value::from)
                        .unwrap_or(Value::Null),
                    _ => json!(row
                        .try_get::<Option<i64>, _>(m.name())
                        .ok()
                        .flatten()
                        .unwrap_or(0)),
                };
                metrics.insert(m.name(), v);
            }
            if let Ok(t) = row.try_get::<i64, _>(TOTAL_ROWS) {
                metrics.insert(TOTAL_ROWS, json!(t));
            }
            ResultRow { dims, metrics }
        })
        .collect())
}

/// `SpecialMetrics.add_special_metric(q, :scroll_depth, ...)`: per dimension, the average over
/// sessions of the deepest scroll, with imported page totals added.
async fn scroll_depth(
    pool: &PgPool,
    q: &Query,
    dims: &[Dim],
) -> Result<HashMap<Vec<String>, Value>, QueryError> {
    let goal_dim = dims
        .iter()
        .any(|d| matches!(d, Dim::Prop(p) if p == "event:goal"));
    if goal_dim {
        return Ok(HashMap::new());
    }
    let dcols: Vec<String> = (0..dims.len()).map(|i| format!("d{i}")).collect();
    let mut qb = Qb::new("WITH nat AS (SELECT ");
    for c in &dcols {
        qb.push(format!("{c}, "));
    }
    qb.push("sum(m)::float8 AS sd_sum, count(*)::float8 AS sd_v FROM (SELECT ");
    for (i, d) in dims.iter().enumerate() {
        push_dim(&mut qb, q, d, Table::Events)?;
        qb.push(format!(" AS d{i}, "));
    }
    qb.push("session_id, max(scroll_depth) AS m FROM events_v2_raw");
    push_events_where(&mut qb, q, true);
    qb.push(" AND name = 'engagement' AND scroll_depth <= 100 GROUP BY ");
    for c in &dcols {
        qb.push(format!("{c}, "));
    }
    qb.push("session_id) x");
    push_group_by(&mut qb, dims.len());
    qb.push(")");
    let plan = import_plan(q, dims).filter(|p| *p == ImportPlan::Table("imported_pages"));
    if let Some(plan) = &plan {
        qb.push(", imp AS (");
        push_imported_part(&mut qb, q, dims, &["sd_sum", "sd_v"], plan);
        qb.push(")");
    }
    qb.push(" SELECT ");
    for c in &dcols {
        qb.push(format!("{c}, "));
    }
    let (s, v) = if plan.is_some() {
        (
            "coalesce(nat.sd_sum, 0) + coalesce(imp.sd_sum, 0)",
            "coalesce(nat.sd_v, 0) + coalesce(imp.sd_v, 0)",
        )
    } else {
        ("coalesce(nat.sd_sum, 0)", "coalesce(nat.sd_v, 0)")
    };
    qb.push(format!(
        "round(({s}) / nullif({v}, 0))::bigint AS v FROM nat"
    ));
    if plan.is_some() {
        if dcols.is_empty() {
            qb.push(" CROSS JOIN imp");
        } else {
            qb.push(format!(" FULL JOIN imp USING ({})", dcols.join(", ")));
        }
    }
    let rows = qb.build().fetch_all(pool).await.map_err(db_err)?;
    Ok(rows
        .iter()
        .map(|row| {
            let key = (0..dims.len())
                .map(|i| {
                    row.try_get::<Option<String>, _>(i)
                        .ok()
                        .flatten()
                        .unwrap_or_default()
                })
                .collect();
            let v: Option<i64> = row.try_get("v").ok().flatten();
            (key, v.map(Value::from).unwrap_or(Value::Null))
        })
        .collect())
}

/// Visitors per dimension key.
async fn visitors_by(
    pool: &PgPool,
    q: &Query,
    dims: &[Dim],
) -> Result<HashMap<Vec<String>, i64>, QueryError> {
    Ok(run_base(pool, q, dims, &[Metric::Visitors], None)
        .await?
        .into_iter()
        .map(|r| {
            let v = r
                .metrics
                .get("visitors")
                .and_then(Value::as_i64)
                .unwrap_or(0);
            (r.dims, v)
        })
        .collect())
}

fn without_goal_and_props(q: &Query) -> Query {
    let mut q = q.clone();
    q.filters
        .retain(|f| !matches!(f.column, Column::Goal | Column::Prop(_)));
    q
}

fn rate(part: i64, total: i64) -> Value {
    if total > 0 {
        json!(((part as f64 / total as f64) * 10000.0).round() / 100.0)
    } else {
        json!(0.0)
    }
}

/// Runs a query: base metrics in SQL, then special metrics, in the order asked for.
pub async fn run(
    pool: &PgPool,
    q: &Query,
    dims: &[Dim],
    metrics: &[Metric],
    page: Option<Page>,
) -> Result<Vec<ResultRow>, QueryError> {
    let special = |m: &Metric| {
        matches!(
            m,
            Metric::ConversionRate
                | Metric::GroupConversionRate
                | Metric::Percentage
                | Metric::ScrollDepth
                | Metric::ExitRate
        )
    };
    let mut base: Vec<Metric> = metrics.iter().copied().filter(|m| !special(m)).collect();
    let needs_visitors = metrics.iter().any(|m| {
        matches!(
            m,
            Metric::ConversionRate | Metric::GroupConversionRate | Metric::Percentage
        )
    });
    if (needs_visitors || base.is_empty()) && !base.contains(&Metric::Visitors) {
        base.push(Metric::Visitors);
    }
    if metrics.contains(&Metric::ExitRate) && !base.contains(&Metric::Visits) {
        base.push(Metric::Visits);
    }
    let rust_order = page.as_ref().is_some_and(|p| {
        p.order_by.iter().any(
            |(k, _)| matches!(k, OrderKey::Metric(m) if special(m) || *m == Metric::TimeOnPage),
        )
    });
    let rust_page = if rust_order { page.clone() } else { None };
    let page = if rust_order { None } else { page };
    let page = page.map(|mut p| {
        if p.order
            .is_none_or(|m| special(&m) || m == Metric::TimeOnPage)
        {
            p.order = base
                .iter()
                .copied()
                .find(|m| *m != Metric::TimeOnPage)
                .or(Some(Metric::Visitors));
        }
        p
    });
    let mut rows = run_base(pool, q, dims, &base, page).await?;
    let totals_q = without_goal_and_props(q);
    if metrics.contains(&Metric::ConversionRate) {
        // SpecialMetrics :conversion_rate: over all visitors without goal/props filters.
        let total = visitors_by(pool, &totals_q, &[])
            .await?
            .into_values()
            .next()
            .unwrap_or(0);
        for r in &mut rows {
            let v = r.metrics["visitors"].as_i64().unwrap_or(0);
            r.metrics.insert("conversion_rate", rate(v, total));
        }
    }
    if metrics.contains(&Metric::GroupConversionRate) {
        // :group_conversion_rate: over visitors with the same dimension values.
        let totals = visitors_by(pool, &totals_q, dims).await?;
        for r in &mut rows {
            let v = r.metrics["visitors"].as_i64().unwrap_or(0);
            let t = totals.get(&r.dims).copied().unwrap_or(0);
            r.metrics.insert("group_conversion_rate", rate(v, t));
        }
    }
    if metrics.contains(&Metric::Percentage) {
        let total = visitors_by(pool, q, &[])
            .await?
            .into_values()
            .next()
            .unwrap_or(0);
        for r in &mut rows {
            let v = r.metrics["visitors"].as_i64().unwrap_or(0);
            let p = if total > 0 {
                rate(v, total)
            } else {
                Value::Null
            };
            r.metrics.insert("percentage", p);
        }
    }
    if metrics.contains(&Metric::ExitRate) {
        // SpecialMetrics :exit_rate: exits (visits by exit page) over that page's pageviews,
        // with top-level exit_page filters removed from the pageviews query.
        let pages: Vec<String> = rows
            .iter()
            .filter_map(|r| r.dims.first().cloned())
            .collect();
        let mut pq = q.clone();
        pq.filters
            .retain(|f| f.tree.is_some() || f.column != Column::SessionOnly("exit_page"));
        let pv: HashMap<String, i64> = if pages.is_empty() {
            HashMap::new()
        } else {
            pq.filters
                .push(Filter::leaf(Column::Event("pathname"), false, pages, None));
            run_base(
                pool,
                &pq,
                &[Dim::Prop("event:page".into())],
                &[Metric::Pageviews],
                None,
            )
            .await?
            .into_iter()
            .filter_map(|r| {
                let v = r.metrics.get("pageviews").and_then(Value::as_i64)?;
                Some((r.dims.into_iter().next()?, v))
            })
            .collect()
        };
        for r in &mut rows {
            let exits = r.metrics.get("visits").and_then(Value::as_i64).unwrap_or(0);
            let rate = match r.dims.first().and_then(|d| pv.get(d)) {
                Some(&p) if p > 0 => json!(((exits as f64 / p as f64) * 1000.0).round() / 10.0),
                _ => Value::Null,
            };
            r.metrics.insert("exit_rate", rate);
        }
    }
    if metrics.contains(&Metric::ScrollDepth) {
        let sd = scroll_depth(pool, q, dims).await?;
        for r in &mut rows {
            r.metrics.insert(
                "scroll_depth",
                sd.get(&r.dims).cloned().unwrap_or(Value::Null),
            );
        }
    }
    if let Some(p) = rust_page {
        sort_rows(&mut rows, &p.order_by);
        let total = rows.len() as i64;
        rows = rows
            .into_iter()
            .skip(p.offset.max(0) as usize)
            .take(p.limit.max(0) as usize)
            .collect();
        for r in &mut rows {
            r.metrics.insert(TOTAL_ROWS, json!(total));
        }
    }
    if dims.is_empty() && rows.is_empty() {
        rows.push(ResultRow::default());
    }
    for r in &mut rows {
        for m in metrics {
            r.metrics.entry(m.name()).or_insert_with(|| zero(*m));
        }
    }
    Ok(rows)
}

fn sort_rows(rows: &mut [ResultRow], order_by: &[(OrderKey, bool)]) {
    use std::cmp::Ordering;
    let num = |v: Option<&Value>| v.and_then(Value::as_f64);
    rows.sort_by(|a, b| {
        for (k, desc) in order_by {
            let o = match k {
                OrderKey::Metric(m) => {
                    match (num(a.metrics.get(m.name())), num(b.metrics.get(m.name()))) {
                        (Some(x), Some(y)) => x.partial_cmp(&y).unwrap_or(Ordering::Equal),
                        // NULLS LAST for descending, first for ascending.
                        (None, Some(_)) => Ordering::Less,
                        (Some(_), None) => Ordering::Greater,
                        (None, None) => Ordering::Equal,
                    }
                }
                OrderKey::Dim(i) => a.dims.get(*i).cmp(&b.dims.get(*i)),
            };
            let o = if *desc { o.reverse() } else { o };
            if o != Ordering::Equal {
                return o;
            }
        }
        a.dims.cmp(&b.dims)
    });
}

/// `Breakdown.maybe_remap_to_group_conversion_rate/2` and `Timeseries`: in v1, a
/// `conversion_rate` per dimension (other than goal or custom props) is the group rate.
fn legacy_metrics(metrics: &[Metric], dims: &[Dim]) -> Vec<Metric> {
    let group = !dims.is_empty()
        && !dims.iter().any(
            |d| matches!(d, Dim::Prop(p) if p == "event:goal" || p.starts_with("event:props:")),
        );
    metrics
        .iter()
        .map(|m| match m {
            Metric::ConversionRate if group => Metric::GroupConversionRate,
            m => *m,
        })
        .collect()
}

/// Back to v1 keys after `legacy_metrics`.
fn legacy_rows(rows: &mut [ResultRow]) {
    for r in rows {
        if let Some(v) = r.metrics.remove("group_conversion_rate") {
            r.metrics.insert("conversion_rate", v);
        }
    }
}

fn zero(m: Metric) -> Value {
    match m {
        Metric::ViewsPerVisit | Metric::ConversionRate | Metric::GroupConversionRate => {
            json!(0.0)
        }
        Metric::TimeOnPage | Metric::ScrollDepth | Metric::Percentage | Metric::ExitRate => {
            Value::Null
        }
        _ => json!(0),
    }
}

// ---------------------------------------------------------------------------------------------
// Stats API v1 endpoints

pub async fn today_in(pool: &PgPool, tz: &str) -> sqlx::Result<Date> {
    sqlx::query_scalar("SELECT (now() AT TIME ZONE $1)::date")
        .bind(tz)
        .fetch_one(pool)
        .await
}

pub async fn now_in(pool: &PgPool, tz: &str) -> sqlx::Result<PrimitiveDateTime> {
    sqlx::query_scalar("SELECT date_trunc('minute', now() AT TIME ZONE $1)")
        .bind(tz)
        .fetch_one(pool)
        .await
}

/// `/api/v1/stats/aggregate` results: `{"visitors": {"value": 1}, ...}`.
pub async fn aggregate(pool: &PgPool, q: &Query, metrics: &[Metric]) -> sqlx::Result<Value> {
    aggregate_compare(pool, q, metrics, None)
        .await
        .map_err(|e| sqlx::Error::Protocol(e.0))
}

/// `Compare.calculate_change/3`.
pub fn change(m: Metric, old: &Value, new: &Value) -> Value {
    match m {
        Metric::ConversionRate | Metric::GroupConversionRate => {
            match (old.as_f64(), new.as_f64()) {
                (Some(o), Some(n)) => json!(((n - o) * 10.0).round() / 10.0),
                _ => Value::Null,
            }
        }
        Metric::ExitRate => match (old.as_f64(), new.as_f64()) {
            (Some(o), Some(n)) => json!(((n - o) * 10.0).round() / 10.0),
            _ => Value::Null,
        },
        Metric::BounceRate => match (old.as_i64(), new.as_i64()) {
            (Some(o), Some(n)) if o > 0 => json!(n - o),
            _ => Value::Null,
        },
        _ => match (old.as_f64(), new.as_f64()) {
            (Some(o), Some(n)) => {
                if o == 0.0 {
                    json!(if n > 0.0 {
                        100
                    } else if n < 0.0 {
                        -100
                    } else {
                        0
                    })
                } else {
                    json!(((n - o) / o * 100.0).round() as i64)
                }
            }
            _ => Value::Null,
        },
    }
}

/// Aggregate with an optional comparison query (`compare=previous_period`): adds `change`.
pub async fn aggregate_compare(
    pool: &PgPool,
    q: &Query,
    metrics: &[Metric],
    compare: Option<&Query>,
) -> Result<Value, QueryError> {
    let cur = run(pool, q, &[], metrics, None).await?.remove(0);
    let prev = match compare {
        Some(cq) => Some(run(pool, cq, &[], metrics, None).await?.remove(0)),
        None => None,
    };
    let mut out = Map::new();
    for m in metrics {
        let v = cur.metrics.get(m.name()).cloned().unwrap_or(Value::Null);
        let mut item = Map::new();
        item.insert("value".into(), v.clone());
        if let Some(p) = &prev {
            let old = p.metrics.get(m.name()).cloned().unwrap_or(Value::Null);
            item.insert("change".into(), change(*m, &old, &v));
            item.insert("comparison_value".into(), old);
        }
        out.insert(m.name().into(), Value::Object(item));
    }
    Ok(Value::Object(out))
}

/// `Comparisons.get_comparison_date_range(_, :previous_period, false)`: the source range
/// trimmed to today, shifted back by its own length.
pub fn previous_period(range: DateRange, today: Date) -> DateRange {
    let last = range.to.min(today).max(range.from);
    let days = (last - range.from).whole_days() + 1;
    DateRange {
        from: range.from - Duration::days(days),
        to: last - Duration::days(days),
    }
}

/// `include.compare` / the dashboard's `comparison` param.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompareMode {
    PreviousPeriod,
    YearOverYear,
    Custom(DateRange),
}

/// `Comparisons.get_comparison_date_range/1` with `match_day_of_week`.
pub fn comparison_range(
    range: DateRange,
    today: Date,
    mode: CompareMode,
    match_day_of_week: bool,
) -> DateRange {
    let src = DateRange {
        from: range.from,
        to: range.to.min(today).max(range.from),
    };
    let cmp = match mode {
        CompareMode::Custom(r) => return r,
        CompareMode::PreviousPeriod => previous_period(range, today),
        CompareMode::YearOverYear => {
            let from = shift_year_back(src.from);
            DateRange {
                from,
                to: from + (src.to - src.from),
            }
        }
    };
    if !match_day_of_week {
        return cmp;
    }
    let first = shift_to_nearest(src.from.weekday(), cmp.from, src.from);
    let shift = first - cmp.from;
    DateRange {
        from: first,
        to: cmp.to + shift,
    }
}

/// Elixir `Date.shift(date, year: -1)`: Feb 29 becomes Feb 28.
fn shift_year_back(d: Date) -> Date {
    Date::from_calendar_date(d.year() - 1, d.month(), d.day()).unwrap_or_else(|_| {
        Date::from_calendar_date(d.year() - 1, d.month(), d.day() - 1).expect("valid date")
    })
}

fn shift_to_nearest(dow: Weekday, date: Date, reject: Date) -> Date {
    if date.weekday() == dow {
        return date;
    }
    let mut next = date + Duration::days(1);
    while next.weekday() != dow {
        next += Duration::days(1);
    }
    let mut prev = date - Duration::days(1);
    while prev.weekday() != dow {
        prev -= Duration::days(1);
    }
    let mut cands = [next, prev];
    // Enum.sort_by is stable: on a tie `next` stays first.
    cands.sort_by_key(|c| (*c - date).whole_days().abs());
    cands.into_iter().find(|c| *c != reject).unwrap_or(next)
}

/// Bucket labels for a timeseries, in order, as upstream fills them.
pub fn buckets(
    range: DateRange,
    interval: Interval,
    realtime: Option<(PrimitiveDateTime, i64)>,
) -> Vec<String> {
    let fmt_dt =
        |t: PrimitiveDateTime| format!("{} {:02}:{:02}:00", t.date(), t.hour(), t.minute());
    let mut out = vec![];
    if let Some((now, minutes)) = realtime {
        let step = if interval == Interval::Hour { 60 } else { 1 };
        let mut t = now - Duration::minutes(minutes - 1);
        if step == 60 {
            t = t.replace_minute(0).unwrap();
        }
        while t <= now {
            out.push(fmt_dt(t));
            t += Duration::minutes(step);
        }
        return out;
    }
    match interval {
        Interval::Date => {
            let mut d = range.from;
            while d <= range.to {
                out.push(d.to_string());
                d += Duration::days(1);
            }
        }
        Interval::Week => {
            let mut d = range.from;
            while d <= range.to {
                out.push(d.to_string());
                d += Duration::days(1);
                while d.weekday() != Weekday::Monday {
                    d += Duration::days(1);
                }
            }
        }
        Interval::Month => {
            let mut d = range.from.replace_day(1).unwrap();
            while d <= range.to {
                out.push(d.to_string());
                d = (d + Duration::days(32)).replace_day(1).unwrap();
            }
        }
        Interval::Hour | Interval::Minute => {
            let step = if interval == Interval::Hour { 60 } else { 1 };
            let mut t = range.from.midnight();
            let end = (range.to + Duration::days(1)).midnight();
            while t < end {
                out.push(fmt_dt(t));
                t += Duration::minutes(step);
            }
        }
    }
    out
}

/// `/api/v1/stats/timeseries` results: `[{"date": "2026-01-01", "visitors": 1}, ...]`,
/// one row per bucket including empty ones.
pub async fn timeseries(
    pool: &PgPool,
    q: &Query,
    metrics: &[Metric],
    interval: Interval,
) -> Result<Value, QueryError> {
    let realtime = match q.realtime_minutes {
        Some(m) => Some((now_in(pool, &q.timezone).await.map_err(db_err)?, m)),
        None => None,
    };
    let dims = [Dim::Time(interval)];
    let mut rows = run(pool, q, &dims, &legacy_metrics(metrics, &dims), None).await?;
    legacy_rows(&mut rows);
    let mut by: HashMap<String, ResultRow> =
        rows.into_iter().map(|r| (r.dims[0].clone(), r)).collect();
    let out = buckets(q.range, interval, realtime)
        .into_iter()
        .map(|label| {
            let found = by.remove(&label);
            let mut item = Map::new();
            item.insert("date".into(), json!(label));
            for m in metrics {
                let v = found
                    .as_ref()
                    .and_then(|r| r.metrics.get(m.name()).cloned())
                    .unwrap_or_else(|| zero(*m));
                item.insert(m.name().into(), v);
            }
            Value::Object(item)
        })
        .collect();
    Ok(Value::Array(out))
}

/// `Legacy.Breakdown.transform_dimensions/1`.
pub fn v1_dims(prop: &str) -> Vec<String> {
    match prop {
        "visit:browser_version" => vec!["visit:browser".into(), prop.into()],
        "visit:os_version" => vec!["visit:os".into(), prop.into()],
        p => vec![p.into()],
    }
}

/// `Legacy.Breakdown.dimension_filters/1` (`@filter_dimensions_not`).
fn v1_dimension_filter(prop: &str) -> Option<Filter> {
    let values: Vec<&str> = match prop {
        "visit:city" => vec!["0"],
        "visit:country" => vec!["", "ZZ"],
        "visit:region" | "visit:utm_medium" | "visit:utm_source" | "visit:utm_campaign"
        | "visit:utm_content" | "visit:utm_term" | "visit:entry_page" | "visit:exit_page" => {
            vec![""]
        }
        _ => return None,
    };
    Some(Filter::leaf(
        property(prop).ok()?.0,
        true,
        values.into_iter().map(String::from).collect(),
        None,
    ))
}

/// Result key of a dimension (`Legacy.Breakdown.result_key/1`).
pub fn result_key(prop: &str) -> String {
    match prop.strip_prefix("event:props:") {
        Some(k) => k.to_string(),
        None => prop.split(':').nth(1).unwrap_or(prop).to_string(),
    }
}

/// `/api/v1/stats/breakdown` results: `[{"<key>": "...", "visitors": 1}, ...]`.
pub async fn breakdown(
    pool: &PgPool,
    q: &Query,
    prop: &str,
    metrics: &[Metric],
    limit: i64,
    page: i64,
) -> Result<Value, QueryError> {
    property(prop)?;
    let mut q = q.clone();
    if let Some(f) = v1_dimension_filter(prop) {
        q.filters.push(f);
    }
    let props = v1_dims(prop);
    let dims: Vec<Dim> = props.iter().cloned().map(Dim::Prop).collect();
    let mut rows = run(
        pool,
        &q,
        &dims,
        &legacy_metrics(metrics, &dims),
        Some(Page {
            order: metrics.first().copied(),
            limit,
            offset: (page - 1) * limit,
            order_by: vec![],
        }),
    )
    .await?;
    legacy_rows(&mut rows);
    let goals = matching_goals(&q);
    let out = rows
        .into_iter()
        .map(|r| {
            let mut item = Map::new();
            for (p, v) in props.iter().zip(r.dims) {
                let v = if p == "event:goal" {
                    v.parse::<usize>()
                        .ok()
                        .and_then(|i| goals.get(i - 1))
                        .map(|g| g.display_name.clone())
                        .unwrap_or_default()
                } else {
                    match (v.is_empty(), blank_label(p)) {
                        (true, Some(b)) => b.to_string(),
                        _ => v,
                    }
                };
                item.insert(result_key(p), json!(v));
            }
            for m in metrics {
                item.insert(
                    m.name().into(),
                    r.metrics.get(m.name()).cloned().unwrap_or_else(|| zero(*m)),
                );
            }
            Value::Object(item)
        })
        .collect();
    Ok(Value::Array(out))
}

/// `/api/v1/stats/realtime/visitors`: unique visitors in the last 5 minutes.
pub async fn current_visitors(pool: &PgPool, site_id: i64) -> sqlx::Result<i64> {
    sqlx::query_scalar(
        "SELECT count(DISTINCT user_id) FROM events_v2_raw WHERE site_id = $1
         AND timestamp >= (now() AT TIME ZONE 'UTC') - interval '5 minutes'",
    )
    .bind(site_id)
    .fetch_one(pool)
    .await
}

/// Most used custom property keys in the query (`FilterSuggestions` "prop_key"), limited to
/// the site's `allowed_event_props` when set.
pub async fn prop_key_suggestions(
    pool: &PgPool,
    q: &Query,
    search: &str,
) -> Result<Vec<String>, QueryError> {
    let mut qb = Qb::new("SELECT k FROM events_v2_raw CROSS JOIN LATERAL unnest(\"meta.key\") AS k");
    push_events_where(&mut qb, q, false);
    qb.push(" AND k ILIKE ");
    qb.push_bind(search.to_string());
    qb.push(" AND (SELECT allowed_event_props IS NULL OR k = ANY(allowed_event_props) FROM sites WHERE id = ");
    qb.push_bind(q.site_id);
    qb.push(") GROUP BY k ORDER BY count(*) DESC, k LIMIT 25");
    let rows = qb.build().fetch_all(pool).await.map_err(db_err)?;
    Ok(rows
        .iter()
        .filter_map(|r| r.try_get::<String, _>(0).ok())
        .collect())
}

/// The site's goals, ordered as upstream lists them.
pub async fn load_goals(pool: &PgPool, site_id: i64) -> sqlx::Result<Vec<Goal>> {
    type GoalRow = (i64, String, Option<String>, Option<String>, i16, Value);
    let rows: Vec<GoalRow> = sqlx::query_as(
        "SELECT id, display_name, event_name, page_path, scroll_threshold, custom_props
         FROM goals WHERE site_id = $1 ORDER BY id",
    )
    .bind(site_id)
    .fetch_all(pool)
    .await?;
    Ok(rows
        .into_iter()
        .map(
            |(id, display_name, event_name, page_path, scroll_threshold, props)| {
                let mut custom_props: Vec<(String, String)> = props
                    .as_object()
                    .map(|o| {
                        o.iter()
                            .map(|(k, v)| (k.clone(), v.as_str().unwrap_or_default().to_string()))
                            .collect()
                    })
                    .unwrap_or_default();
                custom_props.sort();
                Goal {
                    id,
                    display_name,
                    event_name,
                    page_path,
                    scroll_threshold,
                    custom_props,
                }
            },
        )
        .collect())
}

// ---------------------------------------------------------------------------------------------
// Funnels

/// Visitors (sessions) reaching each step, in order, within 24 hours of the first step, as
/// ClickHouse's `windowFunnel(86400)` per session in `Plausible.Stats.Funnel`.
pub async fn funnel_steps(
    pool: &PgPool,
    q: &Query,
    steps: &[Goal],
) -> Result<Vec<i64>, QueryError> {
    if steps.is_empty() {
        return Ok(vec![]);
    }
    let mut qb = Qb::new("WITH base AS (SELECT session_id, timestamp, name, pathname, scroll_depth, \"meta.key\", \"meta.value\" FROM events_v2_raw");
    let mut fq = q.clone();
    fq.filters.retain(|f| f.column != Column::Goal);
    push_events_where(&mut qb, &fq, true);
    qb.push(")");
    for (i, g) in steps.iter().enumerate() {
        qb.push(format!(
            ", s{i} AS (SELECT b.session_id, min(b.timestamp) AS ts"
        ));
        if i == 0 {
            qb.push(", min(b.timestamp) AS t0 FROM base b WHERE ");
            push_goal_match_aliased(&mut qb, g);
        } else {
            qb.push(format!(
                ", min(p.t0) AS t0 FROM base b JOIN s{} p ON p.session_id = b.session_id \
                 AND b.timestamp >= p.ts AND b.timestamp <= p.t0 + interval '1 day' WHERE ",
                i - 1
            ));
            push_goal_match_aliased(&mut qb, g);
        }
        qb.push(" GROUP BY b.session_id)");
    }
    qb.push(" SELECT ");
    for i in 0..steps.len() {
        if i > 0 {
            qb.push(", ");
        }
        qb.push(format!("(SELECT count(*) FROM s{i})::bigint"));
    }
    let row = qb.build().fetch_one(pool).await.map_err(db_err)?;
    Ok((0..steps.len())
        .map(|i| row.try_get::<i64, _>(i).unwrap_or(0))
        .collect())
}

fn push_goal_match_aliased(qb: &mut Qb<'_>, g: &Goal) {
    // Column names are unique in `base`, so the unqualified match works on `b`.
    push_goal_match(qb, g);
}

#[cfg(test)]
mod tests {
    #[test]
    fn comparison_modes() {
        use time::macros::date;
        let r = DateRange {
            from: date!(2023 - 01 - 01),
            to: date!(2023 - 01 - 31),
        };
        let today = date!(2023 - 06 - 01);
        let yoy = comparison_range(r, today, CompareMode::YearOverYear, false);
        assert_eq!(
            (yoy.from, yoy.to),
            (date!(2022 - 01 - 01), date!(2022 - 01 - 31))
        );
        // CE doc: Sunday 2023-01-01 matches Sunday 2022-01-02.
        let m = comparison_range(r, today, CompareMode::YearOverYear, true);
        assert_eq!(
            (m.from, m.to),
            (date!(2022 - 01 - 02), date!(2022 - 02 - 01))
        );
        let pp = comparison_range(r, today, CompareMode::PreviousPeriod, false);
        assert_eq!(
            (pp.from, pp.to),
            (date!(2022 - 12 - 01), date!(2022 - 12 - 31))
        );
        let leap = DateRange {
            from: date!(2024 - 02 - 29),
            to: date!(2024 - 03 - 01),
        };
        let l = comparison_range(
            leap,
            date!(2024 - 06 - 01),
            CompareMode::YearOverYear,
            false,
        );
        assert_eq!(
            (l.from, l.to),
            (date!(2023 - 02 - 28), date!(2023 - 03 - 01))
        );
        let c = DateRange {
            from: date!(2020 - 05 - 05),
            to: date!(2020 - 05 - 09),
        };
        assert_eq!(comparison_range(r, today, CompareMode::Custom(c), true), c);
    }

    use super::*;
    use time::macros::{date, datetime};

    #[test]
    fn previous_period_range() {
        let r = DateRange {
            from: date!(2026 - 03 - 01),
            to: date!(2026 - 03 - 31),
        };
        assert_eq!(
            previous_period(r, date!(2026 - 03 - 10)),
            DateRange {
                from: date!(2026 - 02 - 19),
                to: date!(2026 - 02 - 28)
            }
        );
        let d = DateRange {
            from: date!(2026 - 03 - 10),
            to: date!(2026 - 03 - 10),
        };
        assert_eq!(
            previous_period(d, date!(2026 - 03 - 10)),
            DateRange {
                from: date!(2026 - 03 - 09),
                to: date!(2026 - 03 - 09)
            }
        );
    }

    #[test]
    fn changes() {
        assert_eq!(change(Metric::Visitors, &json!(10), &json!(15)), json!(50));
        assert_eq!(change(Metric::Visitors, &json!(0), &json!(5)), json!(100));
        assert_eq!(
            change(Metric::BounceRate, &json!(40), &json!(35)),
            json!(-5)
        );
        assert_eq!(
            change(Metric::BounceRate, &json!(0), &json!(35)),
            Value::Null
        );
    }

    #[test]
    fn bucket_labels() {
        let r = DateRange {
            from: date!(2026 - 03 - 04),
            to: date!(2026 - 03 - 17),
        };
        assert_eq!(
            buckets(r, Interval::Week, None),
            vec!["2026-03-04", "2026-03-09", "2026-03-16"]
        );
        let d = DateRange {
            from: date!(2026 - 03 - 04),
            to: date!(2026 - 03 - 04),
        };
        let h = buckets(d, Interval::Hour, None);
        assert_eq!(h.len(), 24);
        assert_eq!(h[13], "2026-03-04 13:00:00");
        let rt = buckets(d, Interval::Minute, Some((datetime!(2026-03-04 10:05), 30)));
        assert_eq!(rt.len(), 30);
        assert_eq!(rt[0], "2026-03-04 09:36:00");
        assert_eq!(rt[29], "2026-03-04 10:05:00");
    }
}

/// `Query.get_skip_imported_reason/1`'s query-shape part: `None` when imported data can be
/// merged into this query, otherwise `unsupported_interval` or `unsupported_query`.
pub fn imports_skip_reason(q: &Query, dims: &[Dim]) -> Option<&'static str> {
    if dims
        .iter()
        .any(|d| matches!(d, Dim::Time(Interval::Hour | Interval::Minute)))
    {
        return Some("unsupported_interval");
    }
    let mut q = q.clone();
    q.include_imported = true;
    if import_plan(&q, dims).is_none() {
        return Some("unsupported_query");
    }
    None
}

/// Display name for an `event:goal` dimension value (a 1-based index into the goals that the
/// top-level goal filters match).
pub fn goal_label(q: &Query, idx: &str) -> String {
    idx.parse::<usize>()
        .ok()
        .and_then(|i| matching_goals(q).get(i.wrapping_sub(1)).copied())
        .map(|g| g.display_name.clone())
        .unwrap_or_default()
}

/// `Plausible.Stats.FilterSuggestions.filter_suggestions/4` for everything but `prop_key`
/// and `goal`: the most common values of a dimension in the period matching `search`
/// (`ILIKE %search%`), as `[{value, label}]`, imported values included when the query
/// includes imported data.
pub async fn filter_suggestions(
    pool: &PgPool,
    q: &Query,
    filter: &str,
    search: &str,
) -> Result<Value, QueryError> {
    let (col, on_events) = match filter {
        "page" => ("pathname", true),
        "hostname" => ("hostname", true),
        "entry_page" => ("entry_page", false),
        "exit_page" => ("exit_page", false),
        "source" => ("referrer_source", false),
        "channel" => ("acquisition_channel", false),
        "referrer" => ("referrer", false),
        "utm_source" => ("utm_source", false),
        "utm_medium" => ("utm_medium", false),
        "utm_campaign" => ("utm_campaign", false),
        "utm_content" => ("utm_content", false),
        "utm_term" => ("utm_term", false),
        "browser" => ("browser", false),
        "browser_version" => ("browser_version", false),
        "os" | "operating_system" => ("operating_system", false),
        "os_version" | "operating_system_version" => ("operating_system_version", false),
        "screen" | "screen_size" => ("screen_size", false),
        "country" => ("country_code", false),
        "region" => ("subdivision1_code", false),
        "city" => ("city_geoname_id::text", false),
        _ => return Err(QueryError(format!("Unknown filter `{filter}`"))),
    };
    let geo = matches!(filter, "country" | "region" | "city");
    let pattern = |s: &str| format!("%{}%", s.replace(['%', '_'], ""));
    let like = if matches!(filter, "page" | "entry_page" | "exit_page") {
        pattern(&search.replace('*', ""))
    } else {
        pattern(search)
    };
    // Imported side (`Imported.merge_imported_*_suggestions`).
    let imp_col = match col {
        "city_geoname_id::text" => imported_column(&Column::Event("city_geoname_id")),
        "entry_page" => imported_column(&Column::SessionOnly("entry_page")),
        "exit_page" => imported_column(&Column::SessionOnly("exit_page")),
        c => imported_column(&Column::Event(match c {
            "pathname" => "pathname",
            "hostname" => "hostname",
            "referrer_source" => "referrer_source",
            "acquisition_channel" => "acquisition_channel",
            "referrer" => "referrer",
            "utm_source" => "utm_source",
            "utm_medium" => "utm_medium",
            "utm_campaign" => "utm_campaign",
            "utm_content" => "utm_content",
            "utm_term" => "utm_term",
            "browser" => "browser",
            "browser_version" => "browser_version",
            "operating_system" => "operating_system",
            "operating_system_version" => "operating_system_version",
            "screen_size" => "screen_size",
            "country_code" => "country_code",
            "subdivision1_code" => "subdivision1_code",
            _ => "",
        })),
    };
    let loc_type = match filter {
        "country" => "country",
        "region" => "subdivision",
        _ => "city",
    };
    let name_of = |v: &str| {
        format!("coalesce(nullif(location_name('{loc_type}', {v}), ''), {v})")
    };
    let mut qb = Qb::new("SELECT v, max(label) FROM (SELECT ");
    qb.push(format!("{col} AS v, count(*) AS c FROM "));
    if on_events {
        qb.push("events_v2_raw");
        push_events_where(&mut qb, q, false);
    } else {
        qb.push("sessions_v2_raw");
        push_sessions_where(&mut qb, q);
    }
    if !geo {
        qb.push(format!(" AND {col} ILIKE "));
        qb.push_bind(like.clone());
    }
    qb.push(" GROUP BY 1");
    if let (Some((table, icol)), true) = (imp_col, q.include_imported) {
        let icol = icol.trim_end_matches("::text");
        qb.push(format!(
            " UNION ALL SELECT ({icol})::text, sum(visitors) FROM {table} i"
        ));
        push_imported_where(&mut qb, q, table);
        if !geo {
            qb.push(format!(" AND ({icol})::text ILIKE "));
            qb.push_bind(like.clone());
        }
        qb.push(" GROUP BY 1");
    }
    qb.push(") s CROSS JOIN LATERAL (SELECT ");
    qb.push(if geo { name_of("s.v") } else { "s.v".into() });
    qb.push(" AS label) l WHERE v <> '' AND v <> '0'");
    if geo && !search.is_empty() {
        qb.push(" AND (label ILIKE ");
        qb.push_bind(pattern(search));
        if filter != "city" {
            qb.push(" OR v ILIKE ");
            qb.push_bind(pattern(search));
        }
        qb.push(")");
    }
    qb.push(" GROUP BY v ORDER BY sum(c) DESC, v LIMIT 25");
    let rows = qb.build().fetch_all(pool).await.map_err(db_err)?;
    let mut out: Vec<Value> = vec![];
    if filter == "source" && "direct / none".contains(&search.to_lowercase()) {
        out.push(json!({"value": "Direct / None", "label": "Direct / None"}));
    }
    for r in &rows {
        let v: String = r.try_get(0).unwrap_or_default();
        let label: String = r.try_get(1).unwrap_or_else(|_| v.clone());
        let value = if filter == "city" {
            json!(v.parse::<i64>().unwrap_or(0))
        } else {
            json!(v)
        };
        let label = if filter == "city" && label == v {
            "N/A".to_string()
        } else {
            label
        };
        out.push(json!({"value": value, "label": label}));
    }
    if geo {
        out.truncate(if filter == "country" || !search.is_empty() {
            25
        } else {
            24
        });
    }
    Ok(Value::Array(out))
}

/// `custom_prop_value_filter_suggestions/4`: `(none)` when some events lack the key, then
/// the 25 most used values matching `search`.
pub async fn custom_prop_value_suggestions(
    pool: &PgPool,
    q: &Query,
    key: &str,
    search: &str,
) -> Result<Value, QueryError> {
    let mut none_q = q.clone();
    none_q
        .filters
        .retain(|f| !(f.tree.is_none() && f.column == Column::Prop(key.to_string())));
    let mut qb = Qb::new("SELECT 1 FROM events_v2_raw");
    push_events_where(&mut qb, &none_q, false);
    qb.push(" AND NOT coalesce(");
    qb.push_bind(key.to_string());
    qb.push(" = ANY(\"meta.key\"), false) LIMIT 1");
    let none = !qb.build().fetch_all(pool).await.map_err(db_err)?.is_empty();
    let mut qb = Qb::new("SELECT v FROM (SELECT \"meta.value\"[array_position(\"meta.key\", ");
    qb.push_bind(key.to_string());
    qb.push(")] AS v FROM events_v2_raw");
    push_events_where(&mut qb, q, false);
    qb.push(" AND ");
    qb.push_bind(key.to_string());
    qb.push(" = ANY(\"meta.key\")) s WHERE v ILIKE ");
    qb.push_bind(format!("%{}%", search.replace(['%', '_'], "")));
    qb.push(" GROUP BY v ORDER BY count(*) DESC, v LIMIT 25");
    let rows = qb.build().fetch_all(pool).await.map_err(db_err)?;
    let mut vals: Vec<String> = vec![];
    if none {
        vals.push("(none)".into());
    }
    for r in &rows {
        let v: String = r.try_get(0).unwrap_or_default();
        if !vals.contains(&v) {
            vals.push(v);
        }
    }
    Ok(Value::Array(
        vals.into_iter()
            .map(|v| json!({"value": v, "label": v}))
            .collect(),
    ))
}
