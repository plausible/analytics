//! CE's `PlausibleWeb.Favicon` plug: `GET /favicon/sources/:source` proxies DuckDuckGo's
//! favicon service (so browsers make no third-party requests), mapping categorised source
//! names such as "Google" to a hostname via CE's priv/referer_favicon_domains.json.
//! On any failure it serves a placeholder link icon (`?ui-mode=dark` for the dark one).
//! `GET /favicon/placeholders/:name` serves the placeholders directly.

use std::collections::HashMap;
use std::sync::OnceLock;

use axum::extract::{Path, Query};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::Router;

use crate::api::AppState;

const SOURCE: &str = include_str!("../assets/favicon/link_favicon.svg");
const SOURCE_DARK: &str = include_str!("../assets/favicon/link_favicon_dark.svg");
const SITE: &str = include_str!("../assets/favicon/site_favicon_placeholder.svg");
const SITE_DARK: &str = include_str!("../assets/favicon/site_favicon_placeholder_dark.svg");
/// DuckDuckGo sometimes answers 200 with only a PNG signature; CE treats it as broken.
const DDG_BROKEN: &[u8] = &[137, 80, 78, 71, 13, 10, 26, 10];

/// CE's `@custom_icons`, merged over the generated JSON.
const CUSTOM: &[(&str, &str)] = &[
    ("Brave", "search.brave.com"),
    ("Kagi", "kagi.com"),
    ("Sogou", "sogou.com"),
    ("Wikipedia", "en.wikipedia.org"),
    ("Discord", "discord.com"),
    ("Perplexity", "perplexity.ai"),
    ("Microsoft Teams", "microsoft.com"),
    ("LinkedIn", "linkedin.com"),
    ("Linktree", "linktr.ee"),
    ("Bluesky", "bsky.app"),
    ("Mastodon", "mastodon.social"),
    ("Google Gemini", "gemini.google.com"),
    ("ChatGPT", "chatgpt.com"),
    ("Claude", "claude.ai"),
    ("Phind", "phind.com"),
    ("DeepSeek", "deepseek.com"),
    ("Microsoft Copilot", "copilot.com"),
    ("Grok", "grok.com"),
    ("X (Twitter)", "x.com"),
    ("Microsoft 365", "office.com"),
];

fn domains() -> &'static HashMap<String, String> {
    static D: OnceLock<HashMap<String, String>> = OnceLock::new();
    D.get_or_init(|| {
        let raw = [
            "/static/data/referer_favicon_domains.json",
            "crates/plausible-server/assets/favicon/referer_favicon_domains.json",
        ]
        .iter()
        .find_map(|p| std::fs::read_to_string(p).ok())
        .unwrap_or_default();
        let mut m: HashMap<String, String> = serde_json::from_str(&raw).unwrap_or_default();
        for (k, v) in CUSTOM {
            m.insert((*k).into(), (*v).into());
        }
        m
    })
}

fn client() -> Option<&'static reqwest::Client> {
    static C: OnceLock<Option<reqwest::Client>> = OnceLock::new();
    C.get_or_init(|| {
        reqwest::Client::builder()
            .timeout(std::time::Duration::from_secs(5))
            .build()
            .ok()
    })
    .as_ref()
}

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/favicon/sources/{source}", get(source))
        .route("/favicon/placeholders/{name}", get(placeholder_route))
}

#[derive(serde::Deserialize)]
struct Opts {
    #[serde(rename = "ui-mode")]
    ui_mode: Option<String>,
    placeholder: Option<String>,
}

fn placeholder(name: Option<&str>, mode: Option<&str>) -> Response {
    let body = match (name, mode) {
        (Some("site"), Some("dark")) => SITE_DARK,
        (Some("site"), _) => SITE,
        (_, Some("dark")) => SOURCE_DARK,
        _ => SOURCE,
    };
    (
        [
            (header::CONTENT_TYPE, "image/svg+xml"),
            (header::CACHE_CONTROL, "public, max-age=2592000"),
        ],
        body,
    )
        .into_response()
}

async fn placeholder_route(Path(name): Path<String>, Query(o): Query<Opts>) -> Response {
    placeholder(Some(&name), o.ui_mode.as_deref())
}

/// The hostname DuckDuckGo is asked about: the mapped domain, cut at the first `/`.
fn host_for(source: &str) -> Option<String> {
    let d = domains().get(source).map(String::as_str).unwrap_or(source);
    let host = d.split('/').next().unwrap_or("");
    let ok = !host.is_empty()
        && host.len() <= 253
        && !host.starts_with('.')
        && !host.contains("..")
        && host
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'.' || b == b'-');
    ok.then(|| host.to_ascii_lowercase())
}

async fn source(Path(source): Path<String>, Query(o): Query<Opts>) -> Response {
    let ph = || placeholder(o.placeholder.as_deref(), o.ui_mode.as_deref());
    let (Some(host), Some(client)) = (host_for(&source), client()) else {
        return ph();
    };
    let Ok(resp) = client
        .get(format!("https://icons.duckduckgo.com/ip3/{host}.ico"))
        .send()
        .await
    else {
        return ph();
    };
    if resp.status() != reqwest::StatusCode::OK {
        return ph();
    }
    let mut headers = HeaderMap::new();
    for name in ["content-type", "cache-control", "expires"] {
        if let Some(v) = resp.headers().get(name).and_then(|v| v.to_str().ok()) {
            if let Ok(v) = HeaderValue::from_str(v) {
                headers.insert(name, v);
            }
        }
    }
    let Ok(body) = resp.bytes().await else {
        return ph();
    };
    if body.as_ref() == DDG_BROKEN || body.is_empty() {
        return ph();
    }
    if body.starts_with(b"<svg") {
        headers.insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static("image/svg+xml"),
        );
    }
    // SVGs from third parties may carry scripts: never run or render them as a page.
    headers.insert(
        header::CONTENT_SECURITY_POLICY,
        HeaderValue::from_static("script-src 'none'"),
    );
    headers.insert(
        header::CONTENT_DISPOSITION,
        HeaderValue::from_static("attachment"),
    );
    (StatusCode::OK, headers, body).into_response()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maps_sources_to_hosts() {
        assert_eq!(host_for("ChatGPT").as_deref(), Some("chatgpt.com"));
        assert_eq!(host_for("example.com").as_deref(), Some("example.com"));
        assert!(host_for("Google").is_some());
        assert_eq!(host_for("../etc/passwd"), None);
        assert_eq!(host_for("a b"), None);
    }
}
