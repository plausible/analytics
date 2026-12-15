//! Shared links and public dashboards (CE `/share/:domain?auth=<slug>` and public sites).
//! A password-protected link is unlocked with POST /api/share/:slug/auth, which sets a
//! signed cookie for 24 hours (as CE's shared-link session).

use axum::extract::{Path, Query, State};
use axum::http::HeaderMap;
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use pl_db::sqlx;
use serde::Deserialize;
use serde_json::json;

use crate::api::AppState;
use crate::web::{cookie, rate_limited, set_cookie, ApiError, ApiResult, ClientIp};
use crate::{access, crypto};

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/share/{domain}", get(info))
        .route("/api/share/{slug}/auth", post(unlock))
}

fn cookie_name(slug: &str) -> String {
    format!(
        "_plausible_share_{}",
        slug.replace(|c: char| !c.is_ascii_alphanumeric(), "_")
    )
}

fn now() -> i64 {
    time::OffsetDateTime::now_utc().unix_timestamp()
}

/// Whether the request may read `site_id`'s stats without an API key: a member's session,
/// an unlocked shared link (`auth` param), or a public site.
pub async fn dashboard_access(
    st: &AppState,
    headers: &HeaderMap,
    site_id: i64,
    domain: &str,
    auth: Option<&str>,
) -> Result<bool, ApiError> {
    if let Some(u) = crate::web::session_from_headers(st, headers).await {
        if access::site_role(st, u.user_id, domain).await?.is_some() {
            return Ok(true);
        }
    }
    if let Some(slug) = auth {
        let row: Option<(Option<String>,)> = sqlx::query_as(
            "SELECT password_hash FROM shared_links WHERE site_id = $1 AND slug = $2",
        )
        .bind(site_id)
        .bind(slug)
        .fetch_optional(&st.pool)
        .await?;
        match row {
            Some((None,)) => return Ok(true),
            Some((Some(_),)) => {
                let ok = cookie(headers, &cookie_name(slug))
                    .and_then(|t| crypto::verify(&st.secret_key_base, "shared-link", &t, now()))
                    .is_some_and(|v| v["slug"] == slug);
                if ok {
                    return Ok(true);
                }
            }
            None => {}
        }
    }
    Ok(sqlx::query_scalar("SELECT public FROM sites WHERE id = $1")
        .bind(site_id)
        .fetch_optional(&st.pool)
        .await?
        .unwrap_or(false))
}

#[derive(Deserialize)]
struct InfoQ {
    auth: Option<String>,
}

/// What the shared dashboard page needs before loading stats.
async fn info(
    State(st): State<AppState>,
    headers: HeaderMap,
    Path(domain): Path<String>,
    Query(q): Query<InfoQ>,
) -> ApiResult {
    let row: Option<(i64, String, String, bool)> =
        sqlx::query_as("SELECT id, domain, timezone, public FROM sites WHERE domain = $1")
            .bind(&domain)
            .fetch_optional(&st.pool)
            .await?;
    let (id, domain, timezone, public) = row.ok_or_else(ApiError::not_found)?;
    let link: Option<(String, bool)> = match q.auth.as_deref() {
        Some(slug) => sqlx::query_as("SELECT name, password_hash IS NOT NULL FROM shared_links WHERE site_id = $1 AND slug = $2")
            .bind(id)
            .bind(slug)
            .fetch_optional(&st.pool)
            .await?,
        None => None,
    };
    if link.is_none() && !public && !dashboard_access(&st, &headers, id, &domain, None).await? {
        return Err(ApiError::not_found());
    }
    let unlocked = dashboard_access(&st, &headers, id, &domain, q.auth.as_deref()).await?;
    Ok(Json(json!({
        "domain": domain, "timezone": timezone, "public": public,
        "shared_link": link.as_ref().map(|(name, _)| name),
        "password_required": !unlocked && link.as_ref().is_some_and(|l| l.1),
    })))
}

#[derive(Deserialize)]
struct UnlockBody {
    password: String,
}

async fn unlock(
    State(st): State<AppState>,
    ClientIp(ip): ClientIp,
    Path(slug): Path<String>,
    Json(b): Json<UnlockBody>,
) -> Result<Response, ApiError> {
    if !st.web.limiter.check(&format!("share:{ip}"), 10, 60) {
        return Err(rate_limited());
    }
    let hash: Option<Option<String>> =
        sqlx::query_scalar("SELECT password_hash FROM shared_links WHERE slug = $1")
            .bind(&slug)
            .fetch_optional(&st.pool)
            .await?;
    let Some(hash) = hash else {
        return Err(ApiError::not_found());
    };
    if hash.is_some() && !crypto::verify_password(b.password, hash).await {
        return Err(ApiError::field(
            "password",
            "Incorrect password. Please try again.",
        ));
    }
    let token = crypto::sign(
        &st.secret_key_base,
        "shared-link",
        &json!({ "slug": slug, "exp": now() + 86400 }),
    );
    let (k, v) = set_cookie(&st.web, &cookie_name(&slug), &token, 86400);
    let mut r = Json(json!({ "ok": true })).into_response();
    r.headers_mut().append(k, v.parse().unwrap());
    Ok(r)
}
