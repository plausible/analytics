//! Domain types shared by every crate. No I/O lives here.

pub mod countries;

use serde::Serialize;
use time::PrimitiveDateTime;

/// A site as the ingest path and stats engine need it.
#[derive(Debug, Clone, Serialize)]
pub struct Site {
    pub id: i64,
    pub domain: String,
    pub timezone: String,
    /// CE Shields rules, applied at ingestion.
    #[serde(skip)]
    pub shields: std::sync::Arc<Shields>,
}

impl Site {
    pub fn new(id: i64, domain: String, timezone: String) -> Self {
        Self {
            id,
            domain,
            timezone,
            shields: Default::default(),
        }
    }
}

/// A site's Shields (CE `Plausible.Shields`): IP and country deny lists, page deny patterns,
/// and an optional hostname allow list. Patterns are CE's stored regexes, which are always an
/// escaped literal with `.*` wildcards, so they are matched as globs without a regex engine.
#[derive(Debug, Default)]
pub struct Shields {
    pub ips: Vec<std::net::IpAddr>,
    pub countries: Vec<String>,
    pub pages: Vec<Glob>,
    /// None = no hostname rules (all allowed).
    pub hostnames: Option<Vec<Glob>>,
}

impl Shields {
    pub fn is_empty(&self) -> bool {
        self.ips.is_empty()
            && self.countries.is_empty()
            && self.pages.is_empty()
            && self.hostnames.is_none()
    }
    pub fn ip_blocked(&self, ip: &str) -> bool {
        !self.ips.is_empty()
            && ip
                .parse::<std::net::IpAddr>()
                .is_ok_and(|a| self.ips.contains(&a))
    }
    /// CE checks the unknown country code "ZZ" when geolocation found nothing.
    pub fn country_blocked(&self, cc: &str) -> bool {
        let cc = if cc.is_empty() { "ZZ" } else { cc };
        self.countries.iter().any(|c| c.eq_ignore_ascii_case(cc))
    }
    pub fn page_blocked(&self, path: &str) -> bool {
        self.pages.iter().any(|g| g.matches(path))
    }
    pub fn hostname_allowed(&self, host: &str) -> bool {
        self.hostnames
            .as_ref()
            .is_none_or(|h| h.iter().any(|g| g.matches(host)))
    }
}

/// Literal parts separated by "anything" wildcards.
#[derive(Debug, Clone, PartialEq)]
pub struct Glob(pub Vec<String>);

impl Glob {
    /// Parses CE's `^<Regex.escape(text) with * -> .*>$`.
    pub fn from_ce_regex(re: &str) -> Glob {
        let re = re.strip_prefix('^').unwrap_or(re);
        let re = re.strip_suffix('$').unwrap_or(re);
        let mut parts = vec![String::new()];
        let mut chars = re.chars().peekable();
        while let Some(c) = chars.next() {
            match c {
                '\\' => match chars.next() {
                    Some('t') => parts.last_mut().unwrap().push('\t'),
                    Some('n') => parts.last_mut().unwrap().push('\n'),
                    Some(n) => parts.last_mut().unwrap().push(n),
                    None => {}
                },
                '.' if chars.peek() == Some(&'*') => {
                    chars.next();
                    parts.push(String::new());
                }
                c => parts.last_mut().unwrap().push(c),
            }
        }
        Glob(parts)
    }

    /// Text -> CE's stored regex: Regex.escape, then `*` (and `**`) become `.*`, anchored.
    pub fn ce_regex_for(text: &str) -> String {
        let mut out = String::from("^");
        let mut chars = text.chars().peekable();
        while let Some(c) = chars.next() {
            match c {
                '*' => {
                    while chars.peek() == Some(&'*') {
                        chars.next();
                    }
                    out.push_str(".*");
                }
                c if ".^$+?()[]{}|#-\\=!<>:".contains(c) => {
                    out.push('\\');
                    out.push(c);
                }
                ' ' => out.push_str("\\ "),
                '\t' => out.push_str("\\t"),
                '\n' => out.push_str("\\n"),
                c => out.push(c),
            }
        }
        out.push('$');
        out
    }

    pub fn matches(&self, s: &str) -> bool {
        let p = &self.0;
        if p.len() == 1 {
            return s == p[0];
        }
        let (first, last) = (&p[0], &p[p.len() - 1]);
        if !s.starts_with(first.as_str()) || !s[first.len()..].ends_with(last.as_str()) {
            return false;
        }
        let mut rest = &s[first.len()..s.len() - last.len()];
        for mid in &p[1..p.len() - 1] {
            match rest.find(mid.as_str()) {
                Some(i) => rest = &rest[i + mid.len()..],
                None => return false,
            }
        }
        true
    }
}

#[cfg(test)]
mod shield_tests {
    use super::*;

    #[test]
    fn ce_patterns_roundtrip() {
        assert_eq!(Glob::ce_regex_for("/admin/**"), "^/admin/.*$");
        assert_eq!(Glob::ce_regex_for("*.example.com"), "^.*\\.example\\.com$");
        let g = Glob::from_ce_regex("^/admin/.*$");
        assert!(g.matches("/admin/x/y") && g.matches("/admin/") && !g.matches("/admins"));
        let h = Glob::from_ce_regex(&Glob::ce_regex_for("*.example.com"));
        assert!(
            h.matches("a.example.com") && !h.matches("example.com") && !h.matches("a.exampleXcom")
        );
        assert!(Glob::from_ce_regex("^/a$").matches("/a"));
        let mid = Glob::from_ce_regex("^/a/.*/b/.*/c$");
        assert!(mid.matches("/a/x/b/y/c") && !mid.matches("/a/x/c"));
    }
}

/// One row of the `events` table. Field names mirror upstream `events_v2`.
#[derive(Debug, Clone, Default)]
pub struct Event {
    pub site_id: i64,
    pub timestamp: Option<PrimitiveDateTime>,
    pub name: String,
    pub hostname: String,
    pub pathname: String,
    pub user_id: i64,
    pub session_id: i64,
    pub referrer: String,
    pub referrer_source: String,
    pub click_id_param: String,
    pub utm_medium: String,
    pub utm_source: String,
    pub utm_campaign: String,
    pub utm_content: String,
    pub utm_term: String,
    pub country_code: String,
    pub subdivision1_code: String,
    pub subdivision2_code: String,
    pub city_geoname_id: i32,
    pub screen_size: String,
    pub operating_system: String,
    pub operating_system_version: String,
    pub browser: String,
    pub browser_version: String,
    /// `Plausible.Ingestion.Acquisition.get_channel/5` of the session's attributes.
    pub acquisition_channel: &'static str,
    pub meta_keys: Vec<String>,
    pub meta_values: Vec<String>,
    /// 255 = missing, as upstream.
    pub scroll_depth: i16,
    pub engagement_time: i64,
    pub interactive: bool,
}

/// One row of the `sessions` table. Mutable: updated in place on every event.
#[derive(Debug, Clone)]
pub struct Session {
    pub site_id: i64,
    pub session_id: i64,
    pub user_id: i64,
    pub hostname: String,
    pub start: PrimitiveDateTime,
    pub timestamp: PrimitiveDateTime,
    pub duration: i32,
    pub is_bounce: bool,
    pub entry_page: String,
    pub exit_page: String,
    pub exit_page_hostname: String,
    pub pageviews: i32,
    pub events: i32,
    pub entry_meta_keys: Vec<String>,
    pub entry_meta_values: Vec<String>,
    pub referrer: String,
    pub referrer_source: String,
    pub click_id_param: String,
    pub utm_medium: String,
    pub utm_source: String,
    pub utm_campaign: String,
    pub utm_content: String,
    pub utm_term: String,
    pub country_code: String,
    pub subdivision1_code: String,
    pub subdivision2_code: String,
    pub city_geoname_id: i32,
    pub screen_size: String,
    pub operating_system: String,
    pub operating_system_version: String,
    pub browser: String,
    pub browser_version: String,
    /// `Plausible.Ingestion.Acquisition.get_channel/5` of the session's attributes.
    pub acquisition_channel: &'static str,
}

/// Upstream `Plausible.Ingestion.Request.sanitize_hostname/1`: trim, drop a leading `www.`.
pub fn sanitize_hostname(host: &str) -> String {
    let h = host.trim();
    h.strip_prefix("www.").unwrap_or(h).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn hostname() {
        assert_eq!(sanitize_hostname(" www.example.com "), "example.com");
        assert_eq!(sanitize_hostname("blog.example.com"), "blog.example.com");
    }
}
