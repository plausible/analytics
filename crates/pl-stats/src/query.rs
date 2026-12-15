//! Parsed v1 query: metrics, filters, property.

use crate::period::DateRange;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct QueryError(pub String);

impl std::fmt::Display for QueryError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Metric {
    Visitors,
    Visits,
    Pageviews,
    Events,
    ViewsPerVisit,
    BounceRate,
    VisitDuration,
    ConversionRate,
    GroupConversionRate,
    TimeOnPage,
    ScrollDepth,
    Percentage,
    ExitRate,
}

impl Metric {
    pub fn parse(s: &str) -> Result<Metric, QueryError> {
        Ok(match s {
            "visitors" => Metric::Visitors,
            "visits" => Metric::Visits,
            "pageviews" => Metric::Pageviews,
            "events" => Metric::Events,
            "views_per_visit" => Metric::ViewsPerVisit,
            "bounce_rate" => Metric::BounceRate,
            "visit_duration" => Metric::VisitDuration,
            "conversion_rate" => Metric::ConversionRate,
            "group_conversion_rate" => Metric::GroupConversionRate,
            "time_on_page" => Metric::TimeOnPage,
            "scroll_depth" => Metric::ScrollDepth,
            "percentage" => Metric::Percentage,
            "exit_rate" => Metric::ExitRate,
            // Revenue metrics are EE only upstream.
            other => return Err(QueryError(format!("The metric `{other}` is not recognized. Find valid metrics from the documentation: https://plausible.io/docs/stats-api#metrics"))),
        })
    }
    pub fn name(self) -> &'static str {
        match self {
            Metric::Visitors => "visitors",
            Metric::Visits => "visits",
            Metric::Pageviews => "pageviews",
            Metric::Events => "events",
            Metric::ViewsPerVisit => "views_per_visit",
            Metric::BounceRate => "bounce_rate",
            Metric::VisitDuration => "visit_duration",
            Metric::ConversionRate => "conversion_rate",
            Metric::GroupConversionRate => "group_conversion_rate",
            Metric::TimeOnPage => "time_on_page",
            Metric::ScrollDepth => "scroll_depth",
            Metric::Percentage => "percentage",
            Metric::ExitRate => "exit_rate",
        }
    }
    pub fn is_session(self) -> bool {
        matches!(
            self,
            Metric::Visits | Metric::ViewsPerVisit | Metric::BounceRate | Metric::VisitDuration
        )
    }
}

/// Where a property lives.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Column {
    /// A column present on `events` (event props or merged session props).
    Event(&'static str),
    /// A column present only on `sessions`.
    SessionOnly(&'static str),
    /// `event:props:<key>`
    Prop(String),
    /// `event:goal`: values are goal display names.
    Goal,
}

impl Column {
    pub fn is_event_only(&self) -> bool {
        matches!(
            self,
            Column::Event("name" | "pathname" | "hostname") | Column::Prop(_) | Column::Goal
        )
    }
}

/// Maps a v1 property to its column and to the key used in breakdown results.
pub fn property(p: &str) -> Result<(Column, String), QueryError> {
    if let Some(k) = p.strip_prefix("event:props:") {
        return Ok((Column::Prop(k.to_string()), k.to_string()));
    }
    let col = match p {
        "event:goal" => Column::Goal,
        "visit:channel" => Column::Event("acquisition_channel"),
        "visit:entry_page_hostname" => Column::SessionOnly("hostname"),
        "visit:exit_page_hostname" => Column::SessionOnly("exit_page_hostname"),
        "event:page" => Column::Event("pathname"),
        "event:name" => Column::Event("name"),
        "event:hostname" => Column::Event("hostname"),
        "visit:source" => Column::Event("referrer_source"),
        "visit:referrer" => Column::Event("referrer"),
        "visit:utm_medium" => Column::Event("utm_medium"),
        "visit:utm_source" => Column::Event("utm_source"),
        "visit:utm_campaign" => Column::Event("utm_campaign"),
        "visit:utm_content" => Column::Event("utm_content"),
        "visit:utm_term" => Column::Event("utm_term"),
        "visit:device" | "visit:screen" => Column::Event("screen_size"),
        "visit:country_name" => Column::Event("country_name"),
        "visit:region_name" => Column::Event("region_name"),
        "visit:city_name" => Column::Event("city_name"),
        "visit:browser" => Column::Event("browser"),
        "visit:browser_version" => Column::Event("browser_version"),
        "visit:os" => Column::Event("operating_system"),
        "visit:os_version" => Column::Event("operating_system_version"),
        "visit:country" => Column::Event("country_code"),
        "visit:region" => Column::Event("subdivision1_code"),
        "visit:city" => Column::Event("city_geoname_id"),
        "visit:entry_page" => Column::SessionOnly("entry_page"),
        "visit:exit_page" => Column::SessionOnly("exit_page"),
        _ => {
            return Err(QueryError(format!(
                "Invalid property '{p}'. Please provide a valid property for the breakdown endpoint: https://plausible.io/docs/stats-api#properties"
            )))
        }
    };
    let key = p.split(':').nth(1).unwrap_or(p).to_string();
    Ok((col, key))
}

/// Label upstream shows for an empty value in a breakdown (`Stats.SQL.Expression`).
pub fn blank_label(p: &str) -> Option<&'static str> {
    match p {
        "visit:source" | "visit:referrer" => Some("Direct / None"),
        "visit:channel" => Some("Direct"),
        "visit:utm_medium"
        | "visit:utm_source"
        | "visit:utm_campaign"
        | "visit:utm_content"
        | "visit:utm_term"
        | "visit:device"
        | "visit:os"
        | "visit:os_version"
        | "visit:browser"
        | "visit:browser_version" => Some("(not set)"),
        p if p.starts_with("event:props:") => Some("(none)"),
        _ => None,
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Filter {
    pub column: Column,
    pub negate: bool,
    /// OR-ed exact values.
    pub values: Vec<String>,
    /// Set for pattern filters (wildcards, `matches`, `contains`): a Postgres ARE.
    pub regex: Option<String>,
    /// v2 `{"case_sensitive": false}`.
    pub ci: bool,
    /// v2 `and` / `or` / `not` / `has_done` trees; `column` and `values` are unused then.
    pub tree: Option<Box<Tree>>,
}

/// Logical filter groups of Query API v2 (`not` is `And` with `negate`,
/// `has_not_done` is `HasDone` with `negate`).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Tree {
    And(Vec<Filter>),
    Or(Vec<Filter>),
    HasDone(Vec<Filter>),
}

impl Filter {
    pub fn leaf(column: Column, negate: bool, values: Vec<String>, regex: Option<String>) -> Self {
        Filter {
            column,
            negate,
            values,
            regex,
            ci: false,
            tree: None,
        }
    }

    pub fn tree(t: Tree, negate: bool) -> Self {
        Filter {
            column: Column::Event(""),
            negate,
            values: vec![],
            regex: None,
            ci: false,
            tree: Some(Box::new(t)),
        }
    }

    /// Leaf filters, optionally skipping those under `has_done` (`behavioral_filters: :ignore`).
    pub fn leaves(&self, behavioral: bool) -> Vec<&Filter> {
        match self.tree.as_deref() {
            None => vec![self],
            Some(Tree::HasDone(_)) if !behavioral => vec![],
            Some(Tree::And(fs) | Tree::Or(fs) | Tree::HasDone(fs)) => {
                fs.iter().flat_map(|f| f.leaves(behavioral)).collect()
            }
        }
    }

    pub fn is_behavioral(&self) -> bool {
        matches!(self.tree.as_deref(), Some(Tree::HasDone(_)))
    }
}

/// Postgres ARE matching any of `subs` literally (v2 `contains`).
pub fn contains_regex(subs: &[String]) -> String {
    let alts: Vec<String> = subs.iter().map(|s| regex_escape(s)).collect();
    format!("(?:{})", alts.join("|"))
}

pub fn regex_escape(s: &str) -> String {
    let mut esc = String::with_capacity(s.len() * 2);
    for c in s.chars() {
        if ".^$*+?()[]{}|\\-#".contains(c) {
            esc.push('\\');
        }
        esc.push(c);
    }
    esc
}

/// `Plausible.Stats.Filters.Utils.split_page_patterns/1`: split on `|` not preceded by `\`.
pub fn split_page_patterns(expr: &str) -> Vec<String> {
    let mut out = vec![String::new()];
    let mut prev = '\0';
    for c in expr.chars() {
        if c == '|' && prev != '\\' {
            out.push(String::new());
        } else {
            out.last_mut().unwrap().push(c);
        }
        prev = c;
    }
    out
}

/// `Plausible.Stats.Filters.Utils.page_regex/1` in Postgres ARE syntax.
pub fn page_regex(expr: &str) -> String {
    let alts: Vec<String> = split_page_patterns(expr)
        .into_iter()
        .map(|p| {
            let p = p.replace("\\|", "|");
            let mut esc = String::with_capacity(p.len() * 2);
            for c in p.chars() {
                if ".^$*+?()[]{}|\\-#".contains(c) {
                    esc.push('\\');
                }
                esc.push(c);
            }
            esc.replace("\\*\\*", ".*").replace("\\*", ".*")
        })
        .collect();
    format!("^(?:{})$", alts.join("|"))
}

/// v1 filter syntax: `event:page==/blog/**;visit:source!=Google|Bing`
/// (`LegacyStatsAPIFilterParser`).
pub fn parse_filters(s: &str) -> Result<Vec<Filter>, QueryError> {
    s.split(';')
        .filter(|p| !p.trim().is_empty())
        .map(|part| {
            let (prop, negate, val) = if let Some((a, b)) = part.split_once("!=") {
                (a, true, b)
            } else if let Some((a, b)) = part.split_once("==") {
                (a, false, b)
            } else {
                return Err(QueryError(format!("Invalid filter expression: {part}")));
            };
            let (column, _) = property(prop.trim())?;
            let val = val.trim();
            let (values, regex) = if val.contains('*') && column != Column::Goal {
                (vec![], Some(page_regex(val)))
            } else {
                (
                    split_page_patterns(val)
                        .into_iter()
                        .map(|v| v.trim().replace("\\|", "|"))
                        .collect(),
                    None,
                )
            };
            Ok(Filter::leaf(column, negate, values, regex))
        })
        .collect()
}

/// A row of CE's `goals` table.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Goal {
    pub id: i64,
    pub display_name: String,
    pub event_name: Option<String>,
    pub page_path: Option<String>,
    pub scroll_threshold: i16,
    pub custom_props: Vec<(String, String)>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GoalKind {
    Event,
    Page,
    Scroll,
}

impl Goal {
    /// `Plausible.Goal.type/1`.
    pub fn kind(&self) -> GoalKind {
        match (&self.event_name, self.scroll_threshold) {
            (Some(_), _) => GoalKind::Event,
            (None, t) if t > -1 => GoalKind::Scroll,
            _ => GoalKind::Page,
        }
    }
    /// `Plausible.Stats.Goals.expected_event_name/1`.
    pub fn expected_event_name(&self) -> &str {
        match self.kind() {
            GoalKind::Event => self.event_name.as_deref().unwrap_or(""),
            GoalKind::Page => "pageview",
            GoalKind::Scroll => "engagement",
        }
    }
}

#[derive(Debug, Clone)]
pub struct Query {
    pub site_id: i64,
    pub timezone: String,
    /// Dates in the site's timezone. For `realtime` this is today.
    pub range: DateRange,
    /// `period=realtime`: the last N minutes instead of `range`.
    pub realtime_minutes: Option<i64>,
    pub filters: Vec<Filter>,
    /// The site's goals, needed for `event:goal` filters and breakdowns.
    pub goals: Vec<Goal>,
    /// `with_imported=true`: add rows from completed imports (CE's Imported.merge).
    pub include_imported: bool,
    /// v2 `date_range` given as two datetimes: inclusive naive-UTC bounds that replace `range`.
    pub utc_bounds: Option<(time::PrimitiveDateTime, time::PrimitiveDateTime)>,
}

impl Query {
    pub fn new(site_id: i64, timezone: impl Into<String>, range: DateRange) -> Query {
        Query {
            site_id,
            timezone: timezone.into(),
            range,
            realtime_minutes: None,
            filters: vec![],
            goals: vec![],
            include_imported: false,
            utc_bounds: None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn filters() {
        let f = parse_filters("event:page==/blog/*;visit:source!=Google|Bing").unwrap();
        assert_eq!(f.len(), 2);
        assert_eq!(f[0].column, Column::Event("pathname"));
        assert!(f[1].negate);
        assert_eq!(f[1].values, vec!["Google", "Bing"]);
        assert!(parse_filters("visit:nope==x").is_err());
        let w = parse_filters("event:page==/blog/**").unwrap();
        assert_eq!(w[0].regex.as_deref(), Some("^(?:/blog/.*)$"));
        assert_eq!(page_regex("/a.b|/c*"), "^(?:/a\\.b|/c.*)$");
    }
}
