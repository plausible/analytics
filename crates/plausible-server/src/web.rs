//! Shared pieces of the JSON app API: errors, the login session (CE's `user_sessions` table),
//! CSRF, and a small in-memory rate limiter.
//!
//! Session cookie `_plausible_session` = base64url(user_sessions.token); HttpOnly, SameSite=Lax,
//! Secure when BASE_URL is https. Sessions last 14 days from last use, like CE.
//! Every non-GET request on a session must send `X-CSRF-Token` (from GET /api/auth/csrf).

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use axum::extract::FromRequestParts;
use axum::http::request::Parts;
use axum::http::{header, HeaderMap, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Json;
use hmac::{Hmac, Mac};
use serde_json::json;
use sha2::Sha256;

use crate::api::AppState;
use crate::crypto;

pub const SESSION_COOKIE: &str = "_plausible_session";
pub const TWO_FA_COOKIE: &str = "_plausible_2fa_login";
pub const REMEMBER_2FA_COOKIE: &str = "_plausible_2fa_remember";
pub const SESSION_DAYS: i64 = 14;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Registration {
    Open,
    InviteOnly,
    Closed,
}

pub struct WebConfig {
    pub base_url: String,
    pub secure_cookies: bool,
    pub registration: Registration,
    pub email_verification: bool,
    pub vault: crypto::Vault,
    pub mailer_configured: bool,
    pub limiter: RateLimiter,
}

impl WebConfig {
    pub fn mail_ctx(&self) -> pl_mail::templates::Ctx<'_> {
        pl_mail::templates::Ctx {
            base_url: &self.base_url,
        }
    }
}

// ---------- errors ----------

#[derive(Debug)]
pub enum ApiError {
    Status(StatusCode, String),
    Validation(BTreeMap<String, Vec<String>>),
    Internal(anyhow::Error),
}

pub type ApiResult<T = Json<serde_json::Value>> = Result<T, ApiError>;

impl ApiError {
    pub fn new(status: StatusCode, msg: impl Into<String>) -> Self {
        Self::Status(status, msg.into())
    }
    pub fn field(field: &str, msg: impl Into<String>) -> Self {
        let mut m = BTreeMap::new();
        m.insert(field.to_string(), vec![msg.into()]);
        Self::Validation(m)
    }
    pub fn unauthorized() -> Self {
        Self::new(StatusCode::UNAUTHORIZED, "You need to log in")
    }
    pub fn not_found() -> Self {
        Self::new(StatusCode::NOT_FOUND, "Not found")
    }
    pub fn forbidden() -> Self {
        Self::new(StatusCode::FORBIDDEN, "You don't have access to this")
    }
}

impl<E: Into<anyhow::Error>> From<E> for ApiError {
    fn from(e: E) -> Self {
        Self::Internal(e.into())
    }
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        match self {
            ApiError::Status(s, m) => (s, Json(json!({ "error": m }))).into_response(),
            ApiError::Validation(m) => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({ "errors": m })),
            )
                .into_response(),
            ApiError::Internal(e) => {
                tracing::error!(error = %format!("{e:#}"), "request failed");
                (
                    StatusCode::INTERNAL_SERVER_ERROR,
                    Json(json!({ "error": "Something went wrong" })),
                )
                    .into_response()
            }
        }
    }
}

/// Collects field errors, CE changeset style.
#[derive(Default)]
pub struct Errors(pub BTreeMap<String, Vec<String>>);

impl Errors {
    pub fn add(&mut self, field: &str, msg: impl Into<String>) {
        self.0.entry(field.into()).or_default().push(msg.into());
    }
    pub fn check(self) -> Result<(), ApiError> {
        if self.0.is_empty() {
            Ok(())
        } else {
            Err(ApiError::Validation(self.0))
        }
    }
}

// ---------- cookies ----------

pub fn cookie(headers: &HeaderMap, name: &str) -> Option<String> {
    headers
        .get_all(header::COOKIE)
        .iter()
        .filter_map(|v| v.to_str().ok())
        .flat_map(|v| v.split(';'))
        .filter_map(|p| p.trim().split_once('='))
        .find(|(k, _)| *k == name)
        .map(|(_, v)| v.to_string())
}

pub fn set_cookie(
    cfg: &WebConfig,
    name: &str,
    value: &str,
    max_age_secs: i64,
) -> (header::HeaderName, String) {
    let secure = if cfg.secure_cookies { "; Secure" } else { "" };
    (
        header::SET_COOKIE,
        format!("{name}={value}; Path=/; HttpOnly; SameSite=Lax; Max-Age={max_age_secs}{secure}"),
    )
}

pub fn clear_cookie(cfg: &WebConfig, name: &str) -> (header::HeaderName, String) {
    set_cookie(cfg, name, "", 0)
}

pub fn csrf_for(secret: &str, token: &[u8]) -> String {
    let mut mac = Hmac::<Sha256>::new_from_slice(secret.as_bytes()).expect("key");
    mac.update(b"csrf.");
    mac.update(token);
    crypto::b64url(&mac.finalize().into_bytes())
}

// ---------- current user ----------

#[derive(Clone, Debug)]
#[allow(dead_code)]
pub struct SessionUser {
    pub session_id: i64,
    pub token: Vec<u8>,
    pub user_id: i64,
    pub email: String,
    pub name: Option<String>,
    pub email_verified: bool,
    pub totp_enabled: bool,
    pub theme: Option<String>,
}

/// Logged-in user whose email is verified (when ENABLE_EMAIL_VERIFICATION is on).
pub struct CurrentUser(pub SessionUser);
/// Logged-in user, verified or not (for verification, profile and logout routes).
pub struct AnyUser(pub SessionUser);

async fn load_session(parts: &Parts, st: &AppState) -> Result<SessionUser, ApiError> {
    let raw = cookie(&parts.headers, SESSION_COOKIE).ok_or_else(ApiError::unauthorized)?;
    let token = crypto::b64url_decode(&raw).ok_or_else(ApiError::unauthorized)?;
    type Row = (
        i64,
        i64,
        String,
        Option<String>,
        bool,
        bool,
        Option<String>,
        bool,
    );
    let row: Option<Row> = pl_db::sqlx::query_as(
        "SELECT us.id, u.id, u.email::text, u.name, u.email_verified, u.totp_enabled, u.theme,
                us.last_used_at < now() AT TIME ZONE 'UTC' - interval '5 minutes'
         FROM user_sessions us JOIN users u ON u.id = us.user_id
         WHERE us.token = $1 AND us.timeout_at > now() AT TIME ZONE 'UTC'",
    )
    .bind(&token)
    .fetch_optional(&st.pool)
    .await?;
    let (session_id, user_id, email, name, email_verified, totp_enabled, theme, stale) =
        row.ok_or_else(ApiError::unauthorized)?;
    if !matches!(parts.method, Method::GET | Method::HEAD | Method::OPTIONS) {
        let sent = parts
            .headers
            .get("x-csrf-token")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("");
        if !crypto::constant_eq(
            sent.as_bytes(),
            csrf_for(&st.secret_key_base, &token).as_bytes(),
        ) {
            return Err(ApiError::new(StatusCode::FORBIDDEN, "Invalid CSRF token"));
        }
    }
    if stale {
        let _ = pl_db::sqlx::query(
            "UPDATE user_sessions SET last_used_at = now() AT TIME ZONE 'UTC',
               timeout_at = now() AT TIME ZONE 'UTC' + make_interval(days => $2) WHERE id = $1",
        )
        .bind(session_id)
        .bind(SESSION_DAYS as i32)
        .execute(&st.pool)
        .await;
        let _ = pl_db::sqlx::query(
            "UPDATE users SET last_seen = now() AT TIME ZONE 'UTC' WHERE id = $1",
        )
        .bind(user_id)
        .execute(&st.pool)
        .await;
    }
    Ok(SessionUser {
        session_id,
        token,
        user_id,
        email,
        name,
        email_verified,
        totp_enabled,
        theme,
    })
}

impl FromRequestParts<AppState> for AnyUser {
    type Rejection = ApiError;
    async fn from_request_parts(parts: &mut Parts, st: &AppState) -> Result<Self, ApiError> {
        load_session(parts, st).await.map(AnyUser)
    }
}

impl FromRequestParts<AppState> for CurrentUser {
    type Rejection = ApiError;
    async fn from_request_parts(parts: &mut Parts, st: &AppState) -> Result<Self, ApiError> {
        let u = load_session(parts, st).await?;
        if st.web.email_verification && !u.email_verified {
            return Err(ApiError::new(
                StatusCode::FORBIDDEN,
                "Please verify your email address first",
            ));
        }
        // RequireAccount.maybe_force_2fa: members of a team that enforces 2FA must set it
        // up before anything else (auth routes and team switching stay open).
        let path = parts.uri.path();
        if !u.totp_enabled && !path.starts_with("/api/auth/") && !path.starts_with("/api/teams") {
            let forced: bool = pl_db::sqlx::query_scalar(
                "SELECT EXISTS (SELECT 1 FROM team_memberships tm JOIN teams t ON t.id = tm.team_id
                 WHERE tm.user_id = $1 AND tm.role <> 'guest'
                   AND coalesce((t.policy->>'force_2fa')::boolean, false))",
            )
            .bind(u.user_id)
            .fetch_one(&st.pool)
            .await
            .unwrap_or(false);
            if forced {
                return Err(ApiError::new(
                    StatusCode::FORBIDDEN,
                    "force_2fa: your team requires Two-Factor Authentication. Set it up to continue.",
                ));
            }
        }
        Ok(CurrentUser(u))
    }
}

/// Gravatar id of an email (`Auth.User.profile_img_url`): md5 of the trimmed, lowercased email.
pub fn gravatar_hash(email: &str) -> String {
    use md5::Digest;
    let d = md5::Md5::digest(email.trim().to_lowercase().as_bytes());
    d.iter().map(|b| format!("{b:02x}")).collect()
}

/// Client IP for rate limits.
pub struct ClientIp(pub String);

impl FromRequestParts<AppState> for ClientIp {
    type Rejection = std::convert::Infallible;
    async fn from_request_parts(parts: &mut Parts, _: &AppState) -> Result<Self, Self::Rejection> {
        let peer = parts
            .extensions
            .get::<axum::extract::ConnectInfo<std::net::SocketAddr>>()
            .map(|c| c.0)
            .unwrap_or_else(|| ([127, 0, 0, 1], 0).into());
        Ok(ClientIp(crate::remote_ip::get(&parts.headers, peer)))
    }
}

pub struct UserAgent(pub String);

impl FromRequestParts<AppState> for UserAgent {
    type Rejection = std::convert::Infallible;
    async fn from_request_parts(parts: &mut Parts, _: &AppState) -> Result<Self, Self::Rejection> {
        Ok(UserAgent(
            parts
                .headers
                .get(header::USER_AGENT)
                .and_then(|v| v.to_str().ok())
                .unwrap_or("")
                .to_string(),
        ))
    }
}

// ---------- rate limiting (CE: login 5/min per IP and per email) ----------

#[derive(Default)]
pub struct RateLimiter {
    hits: Mutex<HashMap<String, (Instant, u32)>>,
}

impl RateLimiter {
    /// Fixed window. Returns false when `key` already used `limit` hits in this window.
    pub fn check(&self, key: &str, limit: u32, window_secs: u64) -> bool {
        let mut m = self.hits.lock().unwrap();
        let now = Instant::now();
        if m.len() > 10_000 {
            m.retain(|_, (t, _)| now.duration_since(*t).as_secs() < 3600);
        }
        let e = m.entry(key.to_string()).or_insert((now, 0));
        if now.duration_since(e.0).as_secs() >= window_secs {
            *e = (now, 0);
        }
        e.1 += 1;
        e.1 <= limit
    }
}

pub fn rate_limited() -> ApiError {
    ApiError::new(
        StatusCode::TOO_MANY_REQUESTS,
        "Too many attempts. Please try again later.",
    )
}

pub type Shared = Arc<WebConfig>;

/// The logged-in user for read-only checks outside extractors (no CSRF check: GET semantics).
pub async fn session_from_headers(st: &AppState, headers: &HeaderMap) -> Option<SessionUser> {
    let (mut parts, _) = axum::http::Request::builder()
        .method(Method::GET)
        .body(())
        .ok()?
        .into_parts();
    parts.headers = headers.clone();
    let u = load_session(&parts, st).await.ok()?;
    if st.web.email_verification && !u.email_verified {
        return None;
    }
    Some(u)
}
