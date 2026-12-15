//! Port of `Plausible.Ingestion.Request.build/2`: body parsing and validation.
//!
//! Includes a fast zero-DOM-tree borrowed JSON path for standard tracker payloads
//! (`{"n":"pageview","u":"https://...","d":"...","r":"..."}`), falling back to the general
//! `serde_json::Value` validator for complex props, integer event names, or error reporting.

use std::collections::BTreeMap;

use pl_core::sanitize_hostname;
use serde::Deserialize;
use serde_json::{Map, Value};
use url::Url;

pub const MAX_URL_SIZE: usize = 2_000;
pub const MAX_PROPS: usize = 30;
pub const MAX_PROP_KEY_LEN: usize = 300;
pub const MAX_PROP_VALUE_LEN: usize = 2_000;
pub const MISSING_SCROLL_DEPTH: i16 = 255;
const TOO_LARGE_ENGAGEMENT_TIME: i64 = 30 * 24 * 3600 * 1000;

#[derive(Debug, Clone)]
pub struct Request {
    pub event_name: String,
    pub hostname: String,
    pub pathname: String,
    pub referrer: Option<String>,
    pub domains: Vec<String>,
    pub hash_mode: Option<i64>,
    /// Sorted by key, like an Elixir map with at most 32 keys.
    pub props: BTreeMap<String, String>,
    pub scroll_depth: i16,
    pub engagement_time: i64,
    pub interactive: bool,
    pub query_params: Vec<(String, String)>,
}

impl Request {
    #[inline]
    pub fn query_param(&self, key: &str) -> Option<&str> {
        self.query_params
            .iter()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v.as_str())
    }
}

/// `{"errors": {"field": ["message", ...]}}`, the shape of upstream's `traverse_errors`.
#[derive(Debug, Default, serde::Serialize)]
pub struct RequestErrors {
    pub errors: BTreeMap<&'static str, Vec<String>>,
}

impl RequestErrors {
    fn add(&mut self, field: &'static str, msg: impl Into<String>) {
        self.errors.entry(field).or_default().push(msg.into());
    }
}

/// Fast-path borrowed representation of a standard Plausible tracker payload.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FastPayload<'a> {
    #[serde(borrow)]
    n: Option<&'a str>,
    #[serde(borrow)]
    u: Option<&'a str>,
    #[serde(borrow)]
    d: Option<&'a str>,
    #[serde(borrow)]
    r: Option<&'a str>,
    #[serde(default)]
    w: Option<u32>,
}

/// Zero-`url::Url` fast splitter for clean `http://` / `https://` URLs with no `%` escapes or query.
#[inline]
fn try_fast_url(raw: &str) -> Option<(&str, &str)> {
    let rest = raw
        .strip_prefix("https://")
        .or_else(|| raw.strip_prefix("http://"))?;
    if rest.contains(['%', '?', '#', '@', ':', ' ']) {
        return None;
    }
    let (host, path) = match rest.find('/') {
        Some(i) => (&rest[..i], &rest[i..]),
        None => (rest, "/"),
    };
    if host.is_empty()
        || !host
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'-')
    {
        return None;
    }
    let clean_host = host.strip_prefix("www.").unwrap_or(host);
    let clean_path = path.trim_end();
    let clean_path = if clean_path.is_empty() { "/" } else { clean_path };
    Some((clean_host, clean_path))
}

/// Attempts the fast borrowed JSON path (zero `serde_json::Value` tree, zero `url::Url` allocs!).
fn try_parse_fast(raw: &[u8]) -> Option<Request> {
    let p: FastPayload<'_> = serde_json::from_slice(raw).ok()?;
    let n = p.n?;
    if n.is_empty() || n.len() > 120 || n == "engagement" || GOALS_WITH_PATH.contains(&n) {
        return None;
    }
    let u = p.u?;
    if u.len() > MAX_URL_SIZE {
        return None;
    }
    let (hostname, pathname) = try_fast_url(u)?;
    let d = p.d?.trim();
    if d.is_empty() || d.contains(',') {
        return None;
    }
    let domain = if d
        .bytes()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'-')
    {
        d.strip_prefix("www.").unwrap_or(d).to_string()
    } else {
        sanitize_hostname(d)
    };
    let _ = p.w;
    let referrer = p
        .r
        .filter(|s| !s.is_empty())
        .map(|s| {
            if s.len() <= MAX_URL_SIZE {
                s.to_string()
            } else {
                s.chars().take(MAX_URL_SIZE).collect()
            }
        });
    Some(Request {
        event_name: n.to_string(),
        hostname: hostname.to_string(),
        pathname: pathname.to_string(),
        referrer,
        domains: vec![domain],
        hash_mode: None,
        props: BTreeMap::new(),
        scroll_depth: MISSING_SCROLL_DEPTH,
        engagement_time: 0,
        interactive: true,
        query_params: Vec::new(),
    })
}

fn get<'a>(body: &'a Map<String, Value>, short: &str, long: &str) -> Option<&'a Value> {
    match body.get(short) {
        Some(Value::Null) | None => body.get(long).filter(|v| !v.is_null()),
        v => v,
    }
}

pub fn parse_request(raw: &[u8]) -> Result<Request, RequestErrors> {
    if let Some(fast) = try_parse_fast(raw) {
        return Ok(fast);
    }

    let mut errs = RequestErrors::default();
    let body: Map<String, Value> = match serde_json::from_slice::<Value>(raw) {
        Ok(Value::Object(m)) => m,
        _ => {
            errs.add("request", "Unable to parse request body as json");
            return Err(errs);
        }
    };

    let uri = match get(&body, "u", "url") {
        None => {
            errs.add("url", "is required");
            None
        }
        Some(Value::String(s)) if s.len() <= MAX_URL_SIZE => match Url::parse(s) {
            Ok(u) if u.scheme() == "data" => {
                errs.add("url", "scheme is not allowed");
                None
            }
            Ok(u) => Some(u),
            Err(_) => {
                errs.add("url", "must be a valid url");
                None
            }
        },
        Some(_) => {
            errs.add("url", "must be a valid url");
            None
        }
    };

    let hostname = uri
        .as_ref()
        .and_then(|u| u.host_str())
        .filter(|h| !h.is_empty())
        .map(sanitize_hostname)
        .unwrap_or_else(|| "(none)".to_string());

    let event_name = match get(&body, "n", "name") {
        Some(Value::String(s)) => Some(s.clone()),
        Some(Value::Number(n)) if n.is_i64() || n.is_u64() => Some(n.to_string()),
        Some(_) => {
            errs.add("event_name", "is invalid");
            None
        }
        None => None,
    };

    let hash_mode = get(&body, "h", "hashMode").and_then(Value::as_i64);

    let pathname = match &uri {
        None => "/".to_string(),
        Some(u) => {
            let decoded = percent_decode(u.path());
            let mut p = decoded.trim_end().to_string();
            if p.is_empty() {
                p.push('/');
            }
            if hash_mode == Some(1) {
                if let Some(frag) = u.fragment() {
                    p.push('#');
                    p.push_str(&percent_decode(frag));
                }
            }
            p
        }
    };

    let referrer = match get(&body, "r", "referrer") {
        Some(Value::String(s)) => Some(s.chars().take(MAX_URL_SIZE).collect()),
        _ => None,
    };

    let props_val = get(&body, "m", "meta").or_else(|| get(&body, "p", "props"));
    let sync_path = event_name
        .as_deref()
        .is_some_and(|n| GOALS_WITH_PATH.contains(&n));
    let props = parse_props(props_val, sync_path.then_some(pathname.as_str()));
    if props
        .iter()
        .any(|(k, v)| k.len() > MAX_PROP_KEY_LEN || v.len() > MAX_PROP_VALUE_LEN)
    {
        errs.add(
            "props",
            format!(
                "keys should have at most {MAX_PROP_KEY_LEN} bytes and values {MAX_PROP_VALUE_LEN} bytes"
            ),
        );
    }

    let (mut scroll_depth, mut engagement_time) = (MISSING_SCROLL_DEPTH, 0);
    if event_name.as_deref() == Some("engagement") {
        scroll_depth = parse_scroll_depth(body.get("sd"));
        engagement_time = parse_engagement_time(body.get("e"));
        if scroll_depth == MISSING_SCROLL_DEPTH && engagement_time == 0 {
            errs.add(
                "event_name",
                "engagement event requires a valid integer value for at least one of 'sd' or 'e' fields",
            );
        }
    }

    let interactive = !matches!(get(&body, "i", "interactive"), Some(Value::Bool(false)));

    let query_params = uri
        .as_ref()
        .map(|u| {
            u.query_pairs()
                .map(|(k, v)| (k.into_owned(), v.into_owned()))
                .collect()
        })
        .unwrap_or_default();

    let domains = match get(&body, "d", "domain") {
        Some(Value::String(raw)) => {
            let raw = raw.trim();
            if raw.is_empty() {
                errs.add("domain", "can't be blank");
                vec![]
            } else {
                raw.split(',').map(sanitize_hostname).collect()
            }
        }
        _ => match uri.as_ref().and_then(|u| u.host_str()) {
            Some(h) => vec![sanitize_hostname(h)],
            None => {
                errs.add("domain", "can't be blank");
                vec![]
            }
        },
    };

    match &event_name {
        None => errs.add("event_name", "can't be blank"),
        Some(n) if n.is_empty() => errs.add("event_name", "can't be blank"),
        Some(n) if n.chars().count() > 120 => {
            errs.add("event_name", "should be at most 120 character(s)")
        }
        _ => {}
    }

    if !errs.errors.is_empty() {
        return Err(errs);
    }
    Ok(Request {
        event_name: event_name.unwrap_or_default(),
        hostname,
        pathname,
        referrer,
        domains,
        hash_mode,
        props,
        scroll_depth,
        engagement_time,
        interactive,
        query_params,
    })
}

fn percent_decode(s: &str) -> String {
    url::form_urlencoded::parse(format!("x={}", s.replace('+', "%2B")).as_bytes())
        .next()
        .map(|(_, v)| v.into_owned())
        .unwrap_or_else(|| s.to_string())
}

fn scalar_to_string(v: &Value) -> Option<String> {
    match v {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(b.to_string()),
        Value::Null => Some(String::new()),
        _ => None,
    }
}

const GOALS_WITH_PATH: [&str; 3] = ["404", "WP Form Completions", "Form: Submission"];

fn parse_props(v: Option<&Value>, sync_path: Option<&str>) -> BTreeMap<String, String> {
    let decoded;
    let obj = match v {
        Some(Value::Object(m)) => m,
        Some(Value::String(s)) => match serde_json::from_str::<Value>(s) {
            Ok(Value::Object(m)) => {
                decoded = m;
                &decoded
            }
            _ => return BTreeMap::new(),
        },
        _ => {
            return sync_path
                .map(|p| BTreeMap::from([("path".to_string(), p.to_string())]))
                .unwrap_or_default()
        }
    };
    let kept: Vec<(String, String)> = obj
        .iter()
        .filter_map(|(k, v)| {
            let v = scalar_to_string(v)?;
            if k.trim_start().is_empty() || v.trim_start().is_empty() {
                return None;
            }
            Some((k.clone(), v))
        })
        .collect();
    let path = sync_path
        .filter(|_| !kept.iter().any(|(k, _)| k == "path"))
        .map(|p| ("path".to_string(), p.to_string()));
    path.into_iter()
        .chain(kept.into_iter().rev())
        .take(MAX_PROPS)
        .collect()
}

fn parse_int(v: Option<&Value>) -> Option<i64> {
    match v? {
        Value::Number(n) => n.as_i64(),
        Value::String(s) => s.parse().ok(),
        _ => None,
    }
}

fn parse_scroll_depth(v: Option<&Value>) -> i16 {
    match parse_int(v) {
        Some(sd) if (0..=100).contains(&sd) => sd as i16,
        Some(sd) if sd > 100 => 100,
        _ => MISSING_SCROLL_DEPTH,
    }
}

fn parse_engagement_time(v: Option<&Value>) -> i64 {
    match parse_int(v) {
        Some(e) if (0..TOO_LARGE_ENGAGEMENT_TIME).contains(&e) => e,
        _ => 0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ok(body: &str) -> Request {
        parse_request(body.as_bytes()).expect("valid")
    }

    #[test]
    fn basic_pageview() {
        let r = ok(
            r#"{"n":"pageview","u":"https://www.example.com/a%20b/?utm_source=x","d":"example.com","r":"https://google.com/"}"#,
        );
        assert_eq!(r.event_name, "pageview");
        assert_eq!(r.hostname, "example.com");
        assert_eq!(r.pathname, "/a b/");
        assert_eq!(r.domains, vec!["example.com"]);
        assert_eq!(r.query_param("utm_source"), Some("x"));
    }

    #[test]
    fn fast_path_pageview() {
        let r = ok(
            r#"{"n":"pageview","u":"https://bench.example.com/k6/42","d":"bench.example.com","r":"https://www.google.com/"}"#,
        );
        assert_eq!(r.event_name, "pageview");
        assert_eq!(r.hostname, "bench.example.com");
        assert_eq!(r.pathname, "/k6/42");
        assert_eq!(r.domains, vec!["bench.example.com"]);
        assert_eq!(r.referrer.as_deref(), Some("https://www.google.com/"));
    }

    #[test]
    fn hash_mode() {
        let r = ok(r#"{"n":"pageview","u":"https://e.com/app#/settings","d":"e.com","h":1}"#);
        assert_eq!(r.pathname, "/app#/settings");
    }

    #[test]
    fn multiple_domains_and_integer_name() {
        let r = ok(r#"{"n":404,"u":"https://e.com/x","d":"a.com, www.b.com"}"#);
        assert_eq!(r.event_name, "404");
        assert_eq!(r.domains, vec!["a.com", "b.com"]);
    }

    #[test]
    fn props_from_string_and_filtering() {
        let r = ok(
            r#"{"n":"Signup","u":"https://e.com/","d":"e.com","p":"{\"plan\":\"pro\",\"empty\":\" \",\"nested\":{\"a\":1},\"n\":3}"}"#,
        );
        assert_eq!(r.props.len(), 2);
        assert_eq!(r.props["plan"], "pro");
        assert_eq!(r.props["n"], "3");
    }

    #[test]
    fn errors() {
        let e = parse_request(br#"{"n":"pageview"}"#).unwrap_err();
        assert_eq!(e.errors["url"], vec!["is required"]);
        assert_eq!(e.errors["domain"], vec!["can't be blank"]);
        let e = parse_request(b"not json").unwrap_err();
        assert!(e.errors.contains_key("request"));
        let e =
            parse_request(br#"{"n":"engagement","u":"https://e.com/","d":"e.com"}"#).unwrap_err();
        assert!(e.errors["event_name"][0].contains("'sd' or 'e'"));
    }

    #[test]
    fn engagement() {
        let r = ok(r#"{"n":"engagement","u":"https://e.com/","d":"e.com","sd":150,"e":"1200"}"#);
        assert_eq!(r.scroll_depth, 100);
        assert_eq!(r.engagement_time, 1200);
    }

    #[test]
    fn system_goal_path_prop_sync() {
        let p = |b: &str| parse_request(b.as_bytes()).unwrap().props;
        let r = p(r#"{"n":"404","u":"https://a.com/missing","d":"a.com"}"#);
        assert_eq!(r["path"], "/missing");
        let r = p(r#"{"n":"404","u":"https://a.com/missing","d":"a.com","p":{"path":"/x"}}"#);
        assert_eq!(r["path"], "/x");
        let r = p(r#"{"n":"Signup","u":"https://a.com/missing","d":"a.com"}"#);
        assert!(!r.contains_key("path"));
    }
}
