//! Google Search Console: the site integration (`SiteController.settings_integrations`,
//! `update_google_auth`, `delete_google_auth`), the OAuth callback's "search-console" branch,
//! and `StatsController.google_search_terms` (`Plausible.Google.API.fetch_stats`).

use std::collections::HashMap;

use axum::extract::{Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use pl_db::sqlx;
use pl_stats::query::{Column, Filter};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::access::{self, Role};
use crate::api::AppState;
use crate::crypto;
use crate::web::{ApiError, ApiResult, CurrentUser};

const API_URL: &str = "https://www.googleapis.com";
const VERIFIED_PERMISSION_LEVELS: [&str; 3] = ["siteOwner", "siteFullUser", "siteRestrictedUser"];

pub fn routes() -> Router<AppState> {
    Router::new()
        .route(
            "/api/sites/{domain}/google-search",
            get(status).put(set_property).delete(unlink),
        )
        .route(
            "/api/sites/{domain}/google-search/authorize",
            post(authorize),
        )
        .route("/api/stats/{domain}/google-search-terms", get(search_terms))
}

fn oauth() -> Result<&'static pl_io::ga4::OAuthClient, ApiError> {
    crate::io_routes::io_cfg()
        .google
        .as_ref()
        .ok_or_else(|| ApiError::new(StatusCode::UNPROCESSABLE_ENTITY, "google_not_configured"))
}

fn now() -> i64 {
    time::OffsetDateTime::now_utc().unix_timestamp()
}

fn http() -> reqwest::Client {
    reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(30))
        .build()
        .expect("http client")
}

/// `POST /api/sites/:domain/google-search/authorize`: the Google consent URL
/// (`search_console_authorize_url/1`), state signed for one hour.
async fn authorize(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let client = oauth()?;
    let state = crypto::sign(
        &st.secret_key_base,
        "google-oauth-state",
        &json!({"site_id": a.site.id, "domain": a.site.domain, "user_id": u.user_id,
                "context": "search-console", "exp": now() + 3600}),
    );
    Ok(Json(
        json!({"redirect_url": client.search_console_authorize_url(&state)}),
    ))
}

/// The callback's Search Console branch (`google_search_console_callback/4`): store the
/// tokens and the account email on `google_auth`, clearing any chosen property.
pub(crate) async fn store_auth(
    st: &AppState,
    site_id: i64,
    user_id: i64,
    tokens: &pl_io::ga4::Tokens,
) -> Result<(), ApiError> {
    let email = tokens
        .email
        .as_deref()
        .ok_or_else(|| ApiError::new(StatusCode::BAD_GATEWAY, "no email in Google id_token"))?;
    sqlx::query(
        "INSERT INTO google_auth (user_id, email, refresh_token, access_token, expires, site_id, inserted_at, updated_at)
         VALUES ($1, $2, $3, $4, $5, $6, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')
         ON CONFLICT (site_id) DO UPDATE SET email = EXCLUDED.email,
           refresh_token = EXCLUDED.refresh_token, access_token = EXCLUDED.access_token,
           expires = EXCLUDED.expires, user_id = EXCLUDED.user_id,
           updated_at = EXCLUDED.updated_at, property = NULL",
    )
    .bind(user_id)
    .bind(email)
    .bind(&tokens.refresh_token)
    .bind(&tokens.access_token)
    .bind(tokens.expires_at)
    .bind(site_id)
    .execute(&st.pool)
    .await?;
    Ok(())
}

struct Auth {
    tokens: pl_io::ga4::Tokens,
    email: String,
    property: Option<String>,
}

async fn load_auth(st: &AppState, site_id: i64) -> Result<Option<Auth>, ApiError> {
    type Row = (
        String,
        String,
        String,
        time::PrimitiveDateTime,
        Option<String>,
    );
    let row: Option<Row> = sqlx::query_as(
        "SELECT email, access_token, refresh_token, expires, property FROM google_auth WHERE site_id = $1",
    )
    .bind(site_id)
    .fetch_optional(&st.pool)
    .await?;
    Ok(row.map(
        |(email, access_token, refresh_token, expires_at, property)| Auth {
            tokens: pl_io::ga4::Tokens {
                access_token,
                refresh_token,
                expires_at,
                email: None,
            },
            email,
            property,
        },
    ))
}

/// `maybe_refresh_token/1`: refreshes within 30 s of expiry and saves the new token.
async fn access_token(st: &AppState, site_id: i64, auth: &Auth) -> Result<String, String> {
    let soon = time::OffsetDateTime::now_utc() + time::Duration::seconds(30);
    if auth.tokens.expires_at.assume_utc() >= soon {
        return Ok(auth.tokens.access_token.clone());
    }
    let client = oauth().map_err(|_| "google_not_configured".to_string())?;
    let fresh = client
        .refresh(&auth.tokens.refresh_token)
        .await
        .map_err(|e| {
            tracing::warn!("Google token refresh failed: {e}");
            "google_auth_error".to_string()
        })?;
    let _ = sqlx::query(
        "UPDATE google_auth SET access_token = $2, expires = $3, updated_at = now() AT TIME ZONE 'UTC'
         WHERE site_id = $1",
    )
    .bind(site_id)
    .bind(&fresh.access_token)
    .bind(fresh.expires_at)
    .execute(&st.pool)
    .await;
    Ok(fresh.access_token)
}

/// `fetch_verified_properties/1`
async fn verified_properties(token: &str) -> Result<Vec<String>, String> {
    let resp = http()
        .get(format!("{API_URL}/webmasters/v3/sites"))
        .bearer_auth(token)
        .send()
        .await
        .map_err(|_| "failed_to_list_sites".to_string())?;
    if matches!(resp.status().as_u16(), 401 | 403) {
        return Err("google_auth_error".into());
    }
    if !resp.status().is_success() {
        return Err("failed_to_list_sites".into());
    }
    let body: Value = resp
        .json()
        .await
        .map_err(|_| "failed_to_list_sites".to_string())?;
    Ok(body["siteEntry"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|s| {
            s["permissionLevel"]
                .as_str()
                .is_some_and(|l| VERIFIED_PERMISSION_LEVELS.contains(&l))
        })
        .filter_map(|s| s["siteUrl"].as_str())
        .map(|u| u.trim_end_matches('/').to_string())
        .collect())
}

/// `GET /api/sites/:domain/google-search`: what the integrations page shows.
async fn status(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let configured = crate::io_routes::io_cfg().google.is_some();
    let Some(auth) = load_auth(&st, a.site.id).await? else {
        return Ok(Json(json!({"configured": configured, "connected": false})));
    };
    let props = match access_token(&st, a.site.id, &auth).await {
        Ok(t) => verified_properties(&t).await,
        Err(e) => Err(e),
    };
    let (properties, error) = match props {
        Ok(p) => (json!(p), Value::Null),
        Err(e) => (Value::Null, json!(e)),
    };
    Ok(Json(json!({
        "configured": configured,
        "connected": true,
        "email": auth.email,
        "property": auth.property,
        "properties": properties,
        "error": error,
    })))
}

#[derive(Deserialize)]
struct PropertyBody {
    property: Option<String>,
}

/// `PUT /api/sites/:domain/google-search {property}` (`update_google_auth`).
async fn set_property(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<PropertyBody>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    let property = b.property.filter(|p| !p.is_empty());
    let n = sqlx::query(
        "UPDATE google_auth SET property = $2, updated_at = now() AT TIME ZONE 'UTC' WHERE site_id = $1",
    )
    .bind(a.site.id)
    .bind(&property)
    .execute(&st.pool)
    .await?
    .rows_affected();
    if n == 0 {
        return Err(ApiError::not_found());
    }
    Ok(Json(json!({"property": property})))
}

/// `DELETE /api/sites/:domain/google-search` (`delete_google_auth`).
async fn unlink(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Editor).await?;
    sqlx::query("DELETE FROM google_auth WHERE site_id = $1")
        .bind(a.site.id)
        .execute(&st.pool)
        .await?;
    Ok(Json(json!({"ok": true})))
}

fn property_url(property: &str, page: &str) -> String {
    match property.strip_prefix("sc-domain:") {
        Some(domain) => format!("https://{domain}{page}"),
        None => format!("{property}{page}"),
    }
}

fn split_unescaped_pipes(s: &str) -> Vec<String> {
    let mut out = vec![String::new()];
    let mut prev = '\0';
    for c in s.chars() {
        if c == '|' && prev != '\\' {
            out.push(String::new());
        } else {
            out.last_mut().unwrap().push(c);
        }
        prev = c;
    }
    out
}

fn device(v: &str) -> Option<&'static str> {
    Some(match v {
        "Desktop" => "DESKTOP",
        "Mobile" => "MOBILE",
        "Tablet" => "TABLET",
        _ => return None,
    })
}

/// `SearchConsole.Filters.transform/3`: `None` means `:unsupported_filters`.
pub fn transform(property: &str, filters: &[Filter], search: &str) -> Option<Value> {
    let mut out: Vec<Value> = vec![];
    for f in filters {
        if f.tree.is_some() {
            return None;
        }
        let dimension = match &f.column {
            Column::Event("pathname") | Column::SessionOnly("entry_page") => "page",
            Column::Event("screen_size") => "device",
            Column::Event("country_code") => "country",
            Column::Event("referrer_source") | Column::Event("acquisition_channel") => continue,
            _ => return None,
        };
        if f.negate {
            return None;
        }
        let expression = match (dimension, &f.regex) {
            // matches_wildcard: page_regex(property_url(property, page)) per pattern
            ("page", Some(re)) => {
                let inner = re.strip_prefix("^(?:")?.strip_suffix(")$")?;
                let base = pl_stats::query::regex_escape(&property_url(property, ""));
                split_unescaped_pipes(inner)
                    .iter()
                    .map(|alt| format!("^(?:{base}{alt})$"))
                    .collect::<Vec<_>>()
                    .join("|")
            }
            ("page", None) => f
                .values
                .iter()
                .map(|p| property_url(property, &pl_stats::query::regex_escape(p)))
                .collect::<Vec<_>>()
                .join("|"),
            ("device", None) => f
                .values
                .iter()
                .map(|v| device(v))
                .collect::<Option<Vec<_>>>()?
                .join("|"),
            ("country", None) => f
                .values
                .iter()
                .map(|v| pl_core::countries::alpha3(v))
                .collect::<Option<Vec<_>>>()?
                .join("|"),
            _ => return None,
        };
        out.insert(
            0,
            json!({"dimension": dimension, "operator": "includingRegex", "expression": expression}),
        );
    }
    if !search.is_empty() {
        out.insert(
            0,
            json!({"operator": "includingRegex", "expression": search, "dimension": "query"}),
        );
    }
    Some(if out.is_empty() {
        json!([])
    } else {
        json!([{ "filters": out }])
    })
}

fn form_encode(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'*' | b'-' | b'.' | b'_' => {
                out.push(b as char)
            }
            b' ' => out.push('+'),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

fn round1(x: f64) -> f64 {
    (x * 10.0).round() / 10.0
}

fn code(status: StatusCode, body: Value) -> Response {
    (status, Json(body)).into_response()
}

/// `GET /api/stats/:domain/google-search-terms?period=&limit=&page=&search=`
async fn search_terms(
    State(st): State<AppState>,
    headers: HeaderMap,
    Path(domain): Path<String>,
    Query(p): Query<HashMap<String, String>>,
) -> Response {
    let (site, q, p) = match crate::api::suggestion_query(&st, &headers, domain, p).await {
        Ok(x) => x,
        Err(r) => return r,
    };
    let is_admin = match crate::web::session_from_headers(&st, &headers).await {
        Some(u) => matches!(
            access::site_role(&st, u.user_id, &site.domain).await,
            Ok(Some(a)) if a.role >= Role::Editor
        ),
        None => false,
    };
    let not_configured = json!({"error_code": "not_configured", "is_admin": is_admin});
    let limit: i64 = p.get("limit").and_then(|x| x.parse().ok()).unwrap_or(9);
    let page: i64 = p.get("page").and_then(|x| x.parse().ok()).unwrap_or(0);
    let search = p.get("search").cloned().unwrap_or_default();

    let auth = match load_auth(&st, site.id).await {
        Ok(a) => a,
        Err(e) => return e.into_response(),
    };
    let Some((auth, property)) = auth.and_then(|a| a.property.clone().map(|p| (a, p))) else {
        return code(StatusCode::UNPROCESSABLE_ENTITY, not_configured);
    };
    let Some(groups) = transform(&property, &q.filters, &search) else {
        return code(
            StatusCode::UNPROCESSABLE_ENTITY,
            json!({"error_code": "unsupported_filters"}),
        );
    };
    let fetched = match access_token(&st, site.id, &auth).await {
        Ok(token) => list_stats(&token, &property, &q, limit, page, groups).await,
        Err(e) => Err(e),
    };
    let terms = match fetched {
        Ok(t) => t,
        Err(e) => {
            tracing::error!("Google Search Console fetch_stats failed: {e}");
            return code(StatusCode::BAD_GATEWAY, not_configured);
        }
    };
    if terms.is_empty() {
        // GSC data lags 1-3 days: an empty answer for a recent period is an error in CE.
        let hours: Option<f64> = sqlx::query_scalar(
            "SELECT (extract(epoch FROM now() - ($1::date::timestamp AT TIME ZONE $2)) / 3600)::float8",
        )
        .bind(q.range.from)
        .bind(&q.timezone)
        .fetch_one(&st.pool)
        .await
        .ok();
        if hours.is_some_and(|h| h < 72.0) {
            return code(
                StatusCode::UNPROCESSABLE_ENTITY,
                json!({"error_code": "period_too_recent"}),
            );
        }
    }
    Json(json!({ "results": terms })).into_response()
}

async fn list_stats(
    token: &str,
    property: &str,
    q: &pl_stats::Query,
    limit: i64,
    page: i64,
    groups: Value,
) -> Result<Vec<Value>, String> {
    let body = json!({
        "startDate": q.range.from.to_string(),
        "endDate": q.range.to.to_string(),
        "dimensions": ["query"],
        "rowLimit": limit,
        "startRow": page * limit,
        "dimensionFilterGroups": groups,
    });
    let resp = http()
        .post(format!(
            "{API_URL}/webmasters/v3/sites/{}/searchAnalytics/query",
            form_encode(property)
        ))
        .bearer_auth(token)
        .json(&body)
        .send()
        .await
        .map_err(|_| "failed_to_list_stats".to_string())?;
    let status = resp.status().as_u16();
    if matches!(status, 401 | 403) {
        return Err("google_auth_error".into());
    }
    let v: Value = resp
        .json()
        .await
        .map_err(|_| "failed_to_list_stats".to_string())?;
    if status != 200 {
        return Err(v["error"].to_string());
    }
    Ok(v["rows"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|r| {
            json!({
                "name": r["keys"][0],
                "visitors": r["clicks"],
                "impressions": r["impressions"],
                "ctr": round1(r["ctr"].as_f64().unwrap_or(0.0) * 100.0),
                "position": round1(r["position"].as_f64().unwrap_or(0.0)),
            })
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn transforms_ce_filters() {
        let fs = pl_stats::query::parse_filters(
            "event:page==/blog/**|/a;visit:screen==Mobile;visit:country==EE;visit:source==Google",
        )
        .unwrap();
        let g = transform("sc-domain:example.com", &fs, "plausible").unwrap();
        let f = &g[0]["filters"];
        assert_eq!(f[0]["dimension"], "query");
        let page = f
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["dimension"] == "page")
            .unwrap();
        assert_eq!(
            page["expression"],
            "^(?:https://example\\.com/blog/.*)$|^(?:https://example\\.com/a)$"
        );
        let c = f
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["dimension"] == "country")
            .unwrap();
        assert_eq!(c["expression"], "EST");
        let fs = pl_stats::query::parse_filters("event:page==/x").unwrap();
        let g = transform("https://example.com/", &fs, "").unwrap();
        assert_eq!(g[0]["filters"][0]["expression"], "https://example.com//x");
        assert!(transform(
            "p",
            &pl_stats::query::parse_filters("visit:browser==Chrome").unwrap(),
            ""
        )
        .is_none());
        assert_eq!(transform("p", &[], ""), Some(json!([])));
    }
}
