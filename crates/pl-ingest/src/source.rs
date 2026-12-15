//! Port of `Plausible.Ingestion.Source`: referrer source names with zero-alloc fast paths
//! for top referrers and externalized lazy loading for `referers.yml` / `custom_sources.json`.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use url::Url;

use crate::request::Request;

const CUSTOM_SOURCE_SUFFIXES: &[(&str, &str)] = &[
    ("officeapps.live.com", "Microsoft 365"),
    ("wikipedia.org", "Wikipedia"),
];

struct Db {
    domains: HashMap<Box<str>, Box<str>>,
    canonical: HashMap<Box<str>, Box<str>>,
}

fn find_data_file(rel: &str) -> Option<PathBuf> {
    if let Ok(dir) = std::env::var("PL_DATA_DIR") {
        let p = Path::new(&dir).join(rel);
        if p.exists() {
            return Some(p);
        }
    }
    for base in [
        "/static/data",
        "crates/pl-ingest/data",
        concat!(env!("CARGO_MANIFEST_DIR"), "/data"),
    ] {
        let p = Path::new(base).join(rel);
        if p.exists() {
            return Some(p);
        }
    }
    None
}

fn db() -> &'static Db {
    static DB: OnceLock<Db> = OnceLock::new();
    DB.get_or_init(|| {
        let domains = find_data_file("ref_inspector/referers.yml")
            .or_else(|| find_data_file("referers.yml"))
            .and_then(|p| std::fs::read_to_string(p).ok())
            .map(|raw| parse_referers_yml(&raw))
            .unwrap_or_default();
        let mut canonical: HashMap<Box<str>, Box<str>> = HashMap::new();
        for name in domains.values() {
            canonical.insert(name.to_lowercase().into_boxed_str(), name.clone());
        }
        if let Some(raw) = find_data_file("custom_sources.json")
            .and_then(|p| std::fs::read_to_string(p).ok())
        {
            if let Ok(custom) = serde_json::from_str::<HashMap<String, String>>(&raw) {
                for (k, v) in custom {
                    let vb = v.into_boxed_str();
                    canonical.insert(vb.to_lowercase().into_boxed_str(), vb.clone());
                    canonical.insert(k.into_boxed_str(), vb);
                }
            }
        }
        Db { domains, canonical }
    })
}

fn parse_referers_yml(src: &str) -> HashMap<Box<str>, Box<str>> {
    let mut out = HashMap::new();
    let mut name: Option<Box<str>> = None;
    let mut in_domains = false;
    for line in src.lines() {
        if line.trim_start().starts_with('#') || line.trim().is_empty() {
            continue;
        }
        let indent = line.len() - line.trim_start().len();
        let t = line.trim();
        match indent {
            0 => {
                name = None;
                in_domains = false;
            }
            2 if t.ends_with(':') => {
                name = Some(
                    t.trim_end_matches(':')
                        .trim_matches('"')
                        .to_string()
                        .into_boxed_str(),
                );
                in_domains = false;
            }
            4 => in_domains = t == "domains:",
            _ if in_domains && t.starts_with("- ") => {
                if let Some(n) = &name {
                    let d = t[2..].trim().trim_matches('"').to_lowercase().into_boxed_str();
                    out.entry(d).or_insert_with(|| n.clone());
                }
            }
            _ => {}
        }
    }
    out
}

/// Zero-allocation fast lookup for the top ~20 web referrer hosts (matches CE / RefInspector
/// verbatim without touching `referers.yml` on disk!).
#[inline]
fn fast_source_for_host(host: &str) -> Option<&'static str> {
    Some(match host {
        "google.com" | "google.co.uk" | "google.de" | "google.fr" | "google.co.in"
        | "google.ca" | "google.com.au" | "google.es" | "google.it" | "google.nl"
        | "google.co.jp" | "google.com.br" | "google.pl" => "Google",
        "news.ycombinator.com" => "Hacker News",
        "twitter.com" | "x.com" | "t.co" | "mobile.twitter.com" => "Twitter",
        "facebook.com" | "m.facebook.com" | "l.facebook.com" | "lm.facebook.com" => "Facebook",
        "bing.com" => "Bing",
        "duckduckgo.com" => "DuckDuckGo",
        "reddit.com" | "old.reddit.com" | "out.reddit.com" => "Reddit",
        "github.com" => "GitHub",
        "linkedin.com" | "lnkd.in" => "LinkedIn",
        "youtube.com" | "m.youtube.com" | "youtu.be" => "YouTube",
        "instagram.com" | "l.instagram.com" => "Instagram",
        "chatgpt.com" | "chat.openai.com" => "ChatGPT",
        "perplexity.ai" => "Perplexity",
        "claude.ai" => "Claude",
        "ecosia.org" => "Ecosia",
        "yandex.ru" | "yandex.com" => "Yandex",
        "baidu.com" => "Baidu",
        "producthunt.com" => "Product Hunt",
        "t.me" => "Telegram",
        "pinterest.com" => "Pinterest",
        _ => return None,
    })
}

fn canonical(source: &str) -> String {
    db().canonical
        .get(source.to_lowercase().as_str())
        .map(|s| s.to_string())
        .unwrap_or_else(|| source.to_string())
}

/// Fast zero-alloc extraction of `(scheme, host_without_www, path_without_trailing_slash)` for
/// plain ASCII `http://` / `https://` URLs.
#[inline]
fn fast_split_ref(raw: &str) -> Option<(&str, &str, &str)> {
    let (scheme, rest) = if let Some(r) = raw.strip_prefix("https://") {
        ("https", r)
    } else if let Some(r) = raw.strip_prefix("http://") {
        ("http", r)
    } else {
        return None;
    };
    let end_auth = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let auth = &rest[..end_auth];
    if auth.is_empty() || auth.contains('@') || auth.contains(':') || auth.contains('%') {
        return None;
    }
    if !auth.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'.' || b == b'-') {
        return None;
    }
    let host = auth.strip_prefix("www.").unwrap_or(auth);
    let after = &rest[end_auth..];
    let path_end = after.find(['?', '#']).unwrap_or(after.len());
    let path = after[..path_end].trim_end_matches('/');
    Some((scheme, host, path))
}

fn format_referrer_host(u: &Url) -> String {
    let host = u.host_str().unwrap_or("");
    let host = host.strip_prefix("www.").unwrap_or(host);
    if u.scheme() == "android-app" {
        format!("android-app://{host}")
    } else {
        host.to_string()
    }
}

fn valid_referral(req: &Request) -> Option<Url> {
    let r = Url::parse(req.referrer.as_deref()?).ok()?;
    let host = r.host_str().filter(|h| !h.is_empty())?;
    if !matches!(r.scheme(), "http" | "https" | "android-app") || host == "localhost" {
        return None;
    }
    if pl_core::sanitize_hostname(host) == req.hostname {
        return None;
    }
    Some(r)
}

fn lookup_ref_inspector(u: &Url) -> Option<String> {
    let host = u.host_str()?.to_lowercase();
    let path = u.path().trim_end_matches('/');
    let mut h: &str = &host;
    loop {
        if !path.is_empty() {
            if let Some(n) = db().domains.get(format!("{h}{path}").as_str()) {
                return Some(n.to_string());
            }
        }
        if let Some(n) = db().domains.get(h) {
            return Some(n.to_string());
        }
        match h.split_once('.') {
            Some((_, rest)) if rest.contains('.') => h = rest,
            _ => return None,
        }
    }
}

pub fn from_referrer(referrer: &str) -> Option<String> {
    let trimmed = referrer.trim();
    if let Some((_, host, _)) = fast_split_ref(trimmed) {
        if let Some(known) = fast_source_for_host(host) {
            return Some(known.to_string());
        }
    }
    let u = Url::parse(trimmed).ok()?;
    let host = format_referrer_host(&u);
    let lower = host.to_lowercase();
    if let Some(n) = db().canonical.get(lower.as_str()) {
        return Some(n.to_string());
    }
    for (suffix, name) in CUSTOM_SOURCE_SUFFIXES {
        if lower == *suffix || lower.ends_with(&format!(".{suffix}")) {
            return Some((*name).to_string());
        }
    }
    Some(match lookup_ref_inspector(&u) {
        Some(n) => canonical(&n),
        None => host,
    })
}

/// Fast combined `(referrer_formatted, referrer_source)` resolver on the ingestion hot path.
/// Zero URL/YAML allocations for empty or top-20 referrers!
pub fn resolve_both(req: &Request) -> (String, String) {
    let tagged = req
        .query_param("utm_source")
        .or_else(|| req.query_param("source"))
        .or_else(|| req.query_param("ref"));

    let Some(raw_ref) = req.referrer.as_deref().filter(|s| !s.is_empty()) else {
        return match tagged {
            Some(t) => (String::new(), canonical(t)),
            None => (String::new(), String::new()),
        };
    };

    // Ultra-fast ASCII path
    if let Some((_, host, path)) = fast_split_ref(raw_ref.trim()) {
        if host == "localhost" || host == req.hostname {
            let src = tagged.map(canonical).unwrap_or_default();
            return (String::new(), src);
        }
        let formatted = if path.is_empty() {
            host.to_string()
        } else {
            format!("{host}{path}")
        };
        let src = if let Some(t) = tagged {
            canonical(t)
        } else if let Some(known) = fast_source_for_host(host) {
            known.to_string()
        } else {
            from_referrer(raw_ref).unwrap_or_default()
        };
        return (formatted, src);
    }

    // General path
    let valid = valid_referral(req);
    let formatted = match &valid {
        Some(r) => format!("{}{}", format_referrer_host(r), r.path().trim_end_matches('/')),
        None => String::new(),
    };
    let src = if let Some(t) = tagged {
        canonical(t)
    } else {
        valid
            .as_ref()
            .and_then(|r| from_referrer(r.as_str()))
            .unwrap_or_default()
    };
    (formatted, src)
}

pub fn resolve(req: &Request) -> String {
    resolve_both(req).1
}

pub fn format_referrer(req: &Request) -> String {
    resolve_both(req).0
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::request::parse_request;

    fn req(r: &str, u: &str) -> Request {
        let body = format!(r#"{{"n":"pageview","u":"{u}","d":"e.com","r":"{r}"}}"#);
        parse_request(body.as_bytes()).unwrap()
    }

    #[test]
    fn known_sources() {
        assert_eq!(
            resolve(&req("https://www.google.com/search?q=x", "https://e.com/")),
            "Google"
        );
        assert_eq!(
            resolve(&req("https://chatgpt.com/", "https://e.com/")),
            "ChatGPT"
        );
        assert_eq!(
            resolve(&req("https://en.wikipedia.org/wiki/X", "https://e.com/")),
            "Wikipedia"
        );
        assert_eq!(
            resolve(&req("https://blog.unknown.dev/post/", "https://e.com/")),
            "blog.unknown.dev"
        );
    }

    #[test]
    fn utm_and_self_referral() {
        assert_eq!(
            resolve(&req("", "https://e.com/?utm_source=newsletter")),
            "newsletter"
        );
        assert_eq!(resolve(&req("https://e.com/other", "https://e.com/")), "");
        assert_eq!(
            format_referrer(&req("https://www.news.com/a/", "https://e.com/")),
            "news.com/a"
        );
    }
}
