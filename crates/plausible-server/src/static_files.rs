//! Serves the tracker scripts (as CE's `TrackerPlug`) and the web UI build.
//!
//! STATIC_DIR (default /static) holds `tracker/` (CE's compiled priv/tracker/js) and `ui/`
//! (ui/dist). Both are copied into the image by the Dockerfile.

use std::path::{Component, Path as FsPath, PathBuf};

use axum::extract::{Path, State};
use axum::http::{header, HeaderValue, StatusCode, Uri};
use axum::response::{IntoResponse, Response};
use pl_db::sqlx;

use crate::api::AppState;

pub struct StaticConfig {
    pub tracker_dir: PathBuf,
    pub ui_dir: PathBuf,
    /// priv/tracker/js/plausible-web.js, the template for per-site `pa-<id>.js` scripts.
    pub main_template: Option<String>,
}

impl StaticConfig {
    pub fn from_env() -> Self {
        let root = PathBuf::from(std::env::var("STATIC_DIR").unwrap_or_else(|_| "/static".into()));
        let tracker_dir = root.join("tracker");
        let main_template = std::fs::read_to_string(tracker_dir.join("plausible-web.js")).ok();
        if main_template.is_none() {
            tracker_dir.exists().then(|| {
                tracing::warn!(
                    "tracker build has no plausible-web.js; /js/pa-*.js scripts are unavailable"
                )
            });
        }
        Self {
            ui_dir: root.join("ui"),
            tracker_dir,
            main_template,
        }
    }
}

const BASE_LEGACY: [&str; 3] = ["plausible", "script", "analytics"];
const IGNORE_VARIANTS: [&str; 2] = ["js", "pageleave"];

/// CE `sorted_script_variant`: script.outbound-links.hash.js -> plausible.hash.outbound-links.js
pub fn sorted_variant(name: &str) -> Option<String> {
    let mut parts = name.split('.');
    let base = parts.next()?;
    if !BASE_LEGACY.contains(&base) {
        return None;
    }
    let mut rest: Vec<&str> = parts.filter(|p| !IGNORE_VARIANTS.contains(p)).collect();
    rest.sort_unstable();
    let mut out = vec!["plausible"];
    out.extend(rest);
    out.push("js");
    Some(out.join("."))
}

fn js(body: impl Into<axum::body::Body>, cache: &'static str) -> Response {
    (
        [
            (header::CONTENT_TYPE, "application/javascript"),
            (header::X_CONTENT_TYPE_OPTIONS, "nosniff"),
            (
                header::HeaderName::from_static("cross-origin-resource-policy"),
                "cross-origin",
            ),
            (header::ACCESS_CONTROL_ALLOW_ORIGIN, "*"),
            (header::CACHE_CONTROL, cache),
        ],
        body.into(),
    )
        .into_response()
}

fn json_string(s: &str) -> String {
    serde_json::to_string(s).unwrap_or_else(|_| "\"\"".into())
}

/// CE `Tracker.build_script`: config keys sorted longest first, `true` as `!0`, false omitted.
pub fn build_script(
    template: &str,
    domain: &str,
    endpoint: &str,
    outbound: bool,
    downloads: bool,
    forms: bool,
) -> String {
    let mut parts: Vec<String> = vec![
        format!("domain:{}", json_string(domain)),
        format!("endpoint:{}", json_string(endpoint)),
    ];
    for (k, on) in [
        ("fileDownloads", downloads),
        ("formSubmissions", forms),
        ("outboundLinks", outbound),
    ] {
        if on {
            parts.push(format!("{k}:!0"));
        }
    }
    parts.sort_by_key(|p| std::cmp::Reverse(p.len()));
    template.replace("\"<%= @config_js %>\"", &format!("{{{}}}", parts.join(",")))
}

pub async fn tracker(State(st): State<AppState>, Path(file): Path<String>) -> Response {
    let not_found = || (StatusCode::NOT_FOUND, "Not found").into_response();
    if let Some(id) = file.strip_prefix("pa-").and_then(|f| f.strip_suffix(".js")) {
        let Some(tpl) = st.statics.main_template.as_deref() else {
            return not_found();
        };
        let row: Option<(String, bool, bool, bool)> = sqlx::query_as(
            "SELECT s.domain, t.outbound_links, t.file_downloads, t.form_submissions
             FROM tracker_script_configuration t JOIN sites s ON s.id = t.site_id WHERE t.id = $1",
        )
        .bind(format!("pa-{id}"))
        .fetch_optional(&st.pool)
        .await
        .ok()
        .flatten();
        return match row {
            Some((domain, o, d, f)) => {
                let endpoint = format!("{}/api/event", st.web.base_url);
                js(
                    build_script(tpl, &domain, &endpoint, o, d, f),
                    "public, max-age=300, must-revalidate",
                )
            }
            None => not_found(),
        };
    }
    let name = if file == "p.js" {
        Some(file.clone())
    } else {
        sorted_variant(&file)
    };
    let Some(name) = name else { return not_found() };
    match tokio::fs::read(st.statics.tracker_dir.join(&name)).await {
        Ok(body) => js(body, "public, max-age=86400, must-revalidate"),
        Err(_) => not_found(),
    }
}

fn safe_join(root: &FsPath, rel: &str) -> Option<PathBuf> {
    let rel = FsPath::new(rel.trim_start_matches('/'));
    if rel.components().any(|c| !matches!(c, Component::Normal(_))) {
        return None;
    }
    Some(root.join(rel))
}

fn content_type(p: &FsPath) -> &'static str {
    match p.extension().and_then(|e| e.to_str()).unwrap_or("") {
        "html" => "text/html; charset=utf-8",
        "js" | "mjs" => "application/javascript",
        "css" => "text/css",
        "svg" => "image/svg+xml",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "ico" => "image/x-icon",
        "webp" => "image/webp",
        "woff2" => "font/woff2",
        "woff" => "font/woff",
        "json" | "map" => "application/json",
        "webmanifest" => "application/manifest+json",
        "txt" => "text/plain; charset=utf-8",
        _ => "application/octet-stream",
    }
}

/// UI files, with index.html for every other non-API path (client-side routing).
pub async fn ui(State(st): State<AppState>, uri: Uri) -> Response {
    let path = uri.path();
    if path.starts_with("/api/") {
        return (
            StatusCode::NOT_FOUND,
            axum::Json(serde_json::json!({ "error": "Not found" })),
        )
            .into_response();
    }
    let root = &st.statics.ui_dir;
    if let Some(file) = safe_join(root, path).filter(|p| p.is_file()) {
        if let Ok(body) = tokio::fs::read(&file).await {
            let cache = if path.starts_with("/assets/") {
                "public, max-age=31536000, immutable"
            } else {
                "public, max-age=300"
            };
            let mut r = (StatusCode::OK, body).into_response();
            r.headers_mut().insert(
                header::CONTENT_TYPE,
                HeaderValue::from_static(content_type(&file)),
            );
            r.headers_mut()
                .insert(header::CACHE_CONTROL, HeaderValue::from_static(cache));
            return r;
        }
    }
    match tokio::fs::read(root.join("index.html")).await {
        Ok(body) => (
            [
                (header::CONTENT_TYPE, "text/html; charset=utf-8"),
                (header::CACHE_CONTROL, "no-cache"),
            ],
            body,
        )
            .into_response(),
        Err(_) => (
            StatusCode::NOT_FOUND,
            "The web UI is not built into this image (STATIC_DIR/ui is missing).",
        )
            .into_response(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn variants_sorted_like_ce() {
        assert_eq!(
            sorted_variant("script.outbound-links.hash.js").as_deref(),
            Some("plausible.hash.outbound-links.js")
        );
        assert_eq!(sorted_variant("script.js").as_deref(), Some("plausible.js"));
        assert_eq!(
            sorted_variant("script.pageleave.tagged-events.js").as_deref(),
            Some("plausible.tagged-events.js")
        );
        assert_eq!(sorted_variant("other.js"), None);
    }

    #[test]
    fn script_config() {
        let s = build_script(
            "x(\"<%= @config_js %>\")",
            "a.com",
            "https://p/api/event",
            true,
            false,
            false,
        );
        assert_eq!(
            s,
            "x({endpoint:\"https://p/api/event\",outboundLinks:!0,domain:\"a.com\"})"
        );
    }
}
