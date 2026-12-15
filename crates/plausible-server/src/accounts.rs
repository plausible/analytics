//! Accounts JSON API under /api/auth, following CE's auth rules:
//! registration modes (DISABLE_REGISTRATION, first launch), bcrypt passwords with CE's
//! length + zxcvbn strength rules, email verification codes (4 digits, 4 hours),
//! password reset links (30 minutes, single use), 14-day sessions, TOTP 2FA with
//! recovery codes and "remember this device", and per-user API keys.

use axum::extract::{Path, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use pl_db::sqlx;
use serde::Deserialize;
use serde_json::{json, Value};
use time::OffsetDateTime;

use crate::api::AppState;
use crate::web::{
    clear_cookie, cookie, csrf_for, rate_limited, set_cookie, AnyUser, ApiError, ApiResult,
    ClientIp, CurrentUser, Errors, Registration, SessionUser, UserAgent, REMEMBER_2FA_COOKIE,
    SESSION_COOKIE, SESSION_DAYS, TWO_FA_COOKIE,
};
use crate::{auth, crypto, teams};

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/auth/config", get(config))
        .route("/avatar/{hash}", get(avatar))
        .route("/api/auth/csrf", get(csrf))
        .route("/api/auth/register", post(register))
        .route("/api/auth/login", post(login))
        .route("/api/auth/logout", post(logout))
        .route("/api/auth/me", get(me).put(update_me).delete(delete_me))
        .route("/api/auth/me/email", axum::routing::put(change_email))
        .route("/api/auth/email", axum::routing::put(change_email))
        .route("/api/auth/password", axum::routing::put(change_password))
        .route("/api/auth/delete", post(delete_me))
        .route("/api/auth/me/email/cancel", post(cancel_email_change))
        .route("/api/auth/me/password", axum::routing::put(change_password))
        .route("/api/auth/verify-email", post(verify_email))
        .route("/api/auth/verify-email/resend", post(resend_code))
        .route("/api/auth/password-reset/request", post(reset_request))
        .route("/api/auth/password-reset/confirm", post(reset_confirm))
        .route("/api/auth/sessions", get(list_sessions))
        .route("/api/auth/sessions/others", delete(revoke_other_sessions))
        .route("/api/auth/sessions/{id}", delete(revoke_session))
        .route("/api/auth/api-keys", get(list_keys).post(create_key))
        .route("/api/auth/api-keys/{id}", delete(delete_key))
        .route("/api/auth/totp/setup", post(totp_setup))
        .route("/api/auth/totp/enable", post(totp_enable))
        .route("/api/auth/totp/disable", post(totp_disable))
        .route("/api/auth/totp/recovery-codes", post(totp_recovery_codes))
        .route("/api/auth/totp/verify", post(totp_verify))
        .route("/api/auth/totp/recovery", post(totp_recovery))
}

fn now() -> i64 {
    OffsetDateTime::now_utc().unix_timestamp()
}

async fn first_launch(st: &AppState) -> Result<bool, ApiError> {
    // CE: first launch while there are no users. A passwordless bootstrap owner (from
    // ADMIN_EMAIL / SITES) does not count, so the operator can still claim it.
    Ok(!sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS (SELECT 1 FROM users WHERE password_hash IS NOT NULL)",
    )
    .fetch_one(&st.pool)
    .await?)
}

async fn config(State(st): State<AppState>) -> ApiResult {
    Ok(Json(json!({
        "registration": match st.web.registration {
            Registration::Open => "open",
            Registration::InviteOnly => "invite_only",
            Registration::Closed => "closed",
        },
        "first_launch": first_launch(&st).await?,
        "email_verification": st.web.email_verification,
        "mailer_configured": st.web.mailer_configured,
        "product_name": crate::PRODUCT_NAME,
    })))
}

async fn csrf(State(st): State<AppState>, AnyUser(u): AnyUser) -> ApiResult {
    Ok(Json(
        json!({ "csrf": csrf_for(&st.secret_key_base, &u.token) }),
    ))
}

// ---------- validation ----------

pub fn valid_email(e: &str) -> bool {
    let Some((local, domain)) = e.split_once('@') else {
        return false;
    };
    !local.is_empty()
        && e.len() <= 160
        && domain.contains('.')
        && !domain.starts_with('.')
        && !domain.ends_with('.')
        && !e
            .chars()
            .any(|c| c.is_whitespace() || c == '<' || c == '>' || c == ',')
        && !domain.contains('@')
}

/// CE `validate_password_length` + `validate_password_strength`.
async fn check_password(errs: &mut Errors, field: &str, pw: &str, name: &str, email: &str) {
    if pw.chars().count() < 12 {
        errs.add(field, "has to be at least 12 characters");
    } else if pw.chars().count() > 128 {
        errs.add(field, "cannot be longer than 128 characters");
    } else if pw.len() <= 32 && password_score(pw, name, email).await <= 2 {
        errs.add(field, "is too weak");
    }
}

/// Zero-dependency password strength scorer (0..=4), replacing `zxcvbn` which pulled ~1.5 MB
/// of static dictionaries into `.rodata` and ~13 MB of unreturnable heap.
async fn password_score(pw: &str, name: &str, email: &str) -> u8 {
    password_strength_score(pw, name, email)
}

pub fn password_strength_score(pw: &str, name: &str, email: &str) -> u8 {
    let lower = pw.to_lowercase();
    let mut classes = 0u8;
    if pw.chars().any(|c| c.is_ascii_lowercase()) {
        classes += 1;
    }
    if pw.chars().any(|c| c.is_ascii_uppercase()) {
        classes += 1;
    }
    if pw.chars().any(|c| c.is_ascii_digit()) {
        classes += 1;
    }
    if pw.chars().any(|c| !c.is_ascii_alphanumeric()) {
        classes += 1;
    }
    let unique: std::collections::HashSet<char> = pw.chars().collect();
    if pw.chars().count() < 8 || unique.len() < 4 {
        return 0;
    }
    // Reject obvious passwords containing name or email local-part verbatim.
    for token in [name, email.split('@').next().unwrap_or("")] {
        let t = token.trim().to_lowercase();
        if t.len() >= 4 && lower.contains(&t) {
            return 1;
        }
    }
    let common = ["password", "12345678", "qwerty", "letmein", "plausible", "admin123"];
    if common.iter().any(|c| lower == *c) {
        return 0;
    }
    let pool: f64 = (if pw.chars().any(|c| c.is_ascii_lowercase()) { 26.0 } else { 0.0 })
        + (if pw.chars().any(|c| c.is_ascii_uppercase()) { 26.0 } else { 0.0 })
        + (if pw.chars().any(|c| c.is_ascii_digit()) { 10.0 } else { 0.0 })
        + (if pw.chars().any(|c| !c.is_ascii_alphanumeric()) { 32.0 } else { 0.0 });
    let entropy = (unique.len() as f64) * pool.max(2.0).log2();
    match (entropy as u32, classes) {
        (65.., 3..) => 4,
        (50.., 2..) => 3,
        (36.., _) => 2,
        _ => 1,
    }
}

pub fn password_strength_cli() -> anyhow::Result<()> {
    use std::io::Read;
    let mut buf = String::new();
    std::io::stdin().take(4096).read_to_string(&mut buf)?;
    let mut lines = buf.split('\n');
    let pw = lines.next().unwrap_or("");
    let name = lines.next().unwrap_or("");
    let email = lines.next().unwrap_or("");
    println!("{}", password_strength_score(pw, name, email));
    Ok(())
}

// ---------- sessions ----------

fn device_name(ua: &str) -> String {
    let p = pl_ingest::ua::parse(ua);
    match (p.browser.as_str(), p.os.as_str()) {
        ("", "") => "Unknown".into(),
        (b, "") => b.into(),
        ("", o) => o.into(),
        (b, o) => format!("{b} ({o})"),
    }
}

async fn start_session(
    st: &AppState,
    user_id: i64,
    ua: &str,
) -> Result<Vec<(axum::http::HeaderName, String)>, ApiError> {
    let token = crypto::random_bytes::<32>();
    sqlx::query(
        "INSERT INTO user_sessions (user_id, token, device, last_used_at, timeout_at, inserted_at)
         VALUES ($1, $2, $3, now() AT TIME ZONE 'UTC',
                 now() AT TIME ZONE 'UTC' + make_interval(days => $4), now() AT TIME ZONE 'UTC')",
    )
    .bind(user_id)
    .bind(&token[..])
    .bind(device_name(ua))
    .bind(SESSION_DAYS as i32)
    .execute(&st.pool)
    .await?;
    sqlx::query("UPDATE users SET last_seen = now() AT TIME ZONE 'UTC' WHERE id = $1")
        .bind(user_id)
        .execute(&st.pool)
        .await?;
    Ok(vec![
        set_cookie(
            &st.web,
            SESSION_COOKIE,
            &crypto::b64url(&token),
            SESSION_DAYS * 86400,
        ),
        clear_cookie(&st.web, TWO_FA_COOKIE),
    ])
}

fn with_cookies(cookies: Vec<(axum::http::HeaderName, String)>, body: Value) -> Response {
    let mut r = Json(body).into_response();
    for (k, v) in cookies {
        r.headers_mut().append(k, v.parse().unwrap());
    }
    r
}

async fn user_json(st: &AppState, user_id: i64, token: Option<&[u8]>) -> Result<Value, ApiError> {
    type Row = (
        i64,
        Option<String>,
        String,
        Option<String>,
        bool,
        bool,
        Option<String>,
        bool,
    );
    let (id, name, email, theme, email_verified, totp_enabled, previous_email, has_password): Row =
        sqlx::query_as(
            "SELECT id, name, email::text, theme, email_verified, totp_enabled, previous_email::text,
                    password_hash IS NOT NULL FROM users WHERE id = $1",
        )
        .bind(user_id)
        .fetch_one(&st.pool)
        .await?;
    let teams = teams::user_teams_json(&st.pool, user_id).await?;
    let must_enable_2fa = !totp_enabled
        && teams
            .as_array()
            .is_some_and(|ts| ts.iter().any(|t| t["force_2fa"] == json!(true)));
    let mut v = json!({
        "must_enable_2fa": must_enable_2fa,
        "avatar_url": format!("{}/avatar/{}", st.web.base_url, crate::web::gravatar_hash(&email)),
        "id": id, "name": name, "email": email, "theme": theme.unwrap_or_else(|| "system".into()),
        "email_verified": email_verified, "totp_enabled": totp_enabled,
        "previous_email": previous_email, "has_password": has_password, "teams": teams,
    });
    if let Some(t) = token {
        v["csrf"] = json!(csrf_for(&st.secret_key_base, t));
    }
    Ok(v)
}

// ---------- register / login ----------

#[derive(Deserialize)]
struct RegisterBody {
    name: String,
    email: String,
    password: String,
    password_confirmation: Option<String>,
    invitation_id: Option<String>,
}

async fn register(
    State(st): State<AppState>,
    ClientIp(ip): ClientIp,
    UserAgent(ua): UserAgent,
    Json(b): Json<RegisterBody>,
) -> Result<Response, ApiError> {
    if !st.web.limiter.check(&format!("register:{ip}"), 5, 60) {
        return Err(rate_limited());
    }
    let email = b.email.trim().to_string();
    let name = b.name.trim().to_string();
    let first = first_launch(&st).await?;
    // CE check_registration_enabled: invitations still work in invite_only mode.
    let allowed = first
        || match st.web.registration {
            Registration::Open => true,
            Registration::InviteOnly => b.invitation_id.is_some(),
            Registration::Closed => false,
        };
    if !allowed {
        return Err(ApiError::new(
            StatusCode::FORBIDDEN,
            "Registration is disabled on this instance",
        ));
    }
    let invitation = match &b.invitation_id {
        Some(id) => Some(teams::find_invitation(&st.pool, id).await?.ok_or_else(|| {
            ApiError::new(
                StatusCode::NOT_FOUND,
                "This invitation has expired or is invalid",
            )
        })?),
        None => None,
    };
    let mut errs = Errors::default();
    if name.is_empty() {
        errs.add("name", "Please enter your name");
    }
    if !valid_email(&email) {
        errs.add("email", "has invalid format");
    }
    if let Some(inv) = &invitation {
        if !inv.email.eq_ignore_ascii_case(&email) {
            errs.add("email", "must match the invitation email");
        }
    }
    check_password(&mut errs, "password", &b.password, &name, &email).await;
    if b.password_confirmation
        .as_deref()
        .is_some_and(|c| c != b.password)
    {
        errs.add("password_confirmation", "does not match password");
    }
    // A passwordless bootstrap owner can be claimed on first launch only.
    let existing: Option<(i64, bool)> =
        sqlx::query_as("SELECT id, password_hash IS NOT NULL FROM users WHERE email = $1")
            .bind(&email)
            .fetch_optional(&st.pool)
            .await?;
    if matches!(existing, Some((_, true))) || (existing.is_some() && !first) {
        errs.add("email", "has already been taken");
    }
    errs.check()?;

    let hash = crypto::hash_password(b.password.clone()).await?;
    // Invited users have proven their address by clicking the emailed link.
    let verified = !st.web.email_verification || invitation.is_some();
    let user_id: i64 = match existing {
        Some((id, _)) => {
            sqlx::query("UPDATE users SET name = $2, password_hash = $3, email_verified = $4, updated_at = now() AT TIME ZONE 'UTC' WHERE id = $1")
                .bind(id).bind(&name).bind(&hash).bind(verified)
                .execute(&st.pool).await?;
            id
        }
        None => sqlx::query_scalar(
            "INSERT INTO users (email, name, password_hash, email_verified, inserted_at, updated_at)
             VALUES ($1, $2, $3, $4, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC') RETURNING id",
        )
        .bind(&email).bind(&name).bind(&hash).bind(verified)
        .fetch_one(&st.pool)
        .await?,
    };
    if let Some(inv) = invitation {
        teams::accept_invitation(&st, &inv, user_id).await?;
    }
    if !verified {
        issue_code(&st, user_id, &email, Some(&name)).await?;
    } else {
        let _ = pl_mail::enqueue(
            &st.pool,
            &pl_mail::templates::welcome(&st.web.mail_ctx(), &email, Some(&name)),
        )
        .await;
    }
    let cookies = start_session(&st, user_id, &ua).await?;
    let token = crypto::b64url_decode(cookies[0].1.split(['=', ';']).nth(1).unwrap_or(""))
        .unwrap_or_default();
    Ok(with_cookies(
        cookies,
        user_json(&st, user_id, Some(&token)).await?,
    ))
}

#[derive(Deserialize)]
struct LoginBody {
    email: String,
    password: String,
}

async fn login(
    State(st): State<AppState>,
    ClientIp(ip): ClientIp,
    UserAgent(ua): UserAgent,
    headers: HeaderMap,
    Json(b): Json<LoginBody>,
) -> Result<Response, ApiError> {
    let email = b.email.trim().to_lowercase();
    if !st.web.limiter.check(&format!("login:ip:{ip}"), 5, 60)
        || !st.web.limiter.check(&format!("login:user:{email}"), 5, 60)
    {
        return Err(rate_limited());
    }
    let row: Option<(i64, Option<String>, bool, Option<String>)> = sqlx::query_as(
        "SELECT id, password_hash, totp_enabled, totp_token FROM users WHERE email = $1",
    )
    .bind(&email)
    .fetch_optional(&st.pool)
    .await?;
    let hash = row.as_ref().and_then(|r| r.1.clone());
    if !crypto::verify_password(b.password, hash).await {
        tracing::info!(email = %email, "[login] wrong email or password");
        return Err(ApiError::new(
            StatusCode::UNAUTHORIZED,
            "Wrong email or password. Please try again.",
        ));
    }
    let (user_id, _, totp_enabled, totp_token) = row.unwrap();
    if totp_enabled {
        // CE: a signed "remember 2FA" cookie bound to the user's current totp_token skips the prompt.
        let remembered = cookie(&headers, REMEMBER_2FA_COOKIE)
            .and_then(|t| crypto::verify(&st.secret_key_base, "2fa-remember", &t, now()))
            .is_some_and(|v| v["uid"] == user_id && v["tt"].as_str() == totp_token.as_deref());
        if !remembered {
            let pending = crypto::sign(
                &st.secret_key_base,
                "2fa-login",
                &json!({ "uid": user_id, "exp": now() + 300 }),
            );
            return Ok(with_cookies(
                vec![set_cookie(&st.web, TWO_FA_COOKIE, &pending, 300)],
                json!({ "totp_required": true }),
            ));
        }
    }
    let cookies = start_session(&st, user_id, &ua).await?;
    let token = crypto::b64url_decode(cookies[0].1.split(['=', ';']).nth(1).unwrap_or(""))
        .unwrap_or_default();
    Ok(with_cookies(
        cookies,
        user_json(&st, user_id, Some(&token)).await?,
    ))
}

async fn logout(State(st): State<AppState>, AnyUser(u): AnyUser) -> Result<Response, ApiError> {
    sqlx::query("DELETE FROM user_sessions WHERE id = $1")
        .bind(u.session_id)
        .execute(&st.pool)
        .await?;
    Ok(with_cookies(
        vec![clear_cookie(&st.web, SESSION_COOKIE)],
        json!({ "ok": true }),
    ))
}

// ---------- profile ----------

async fn me(State(st): State<AppState>, AnyUser(u): AnyUser) -> ApiResult {
    Ok(Json(user_json(&st, u.user_id, Some(&u.token)).await?))
}

#[derive(Deserialize)]
struct UpdateMe {
    name: Option<String>,
    theme: Option<String>,
}

async fn update_me(
    State(st): State<AppState>,
    AnyUser(u): AnyUser,
    Json(b): Json<UpdateMe>,
) -> ApiResult {
    let mut errs = Errors::default();
    if b.name.as_deref().is_some_and(|n| n.trim().is_empty()) {
        errs.add("name", "can't be blank");
    }
    if b.theme
        .as_deref()
        .is_some_and(|t| !matches!(t, "system" | "light" | "dark"))
    {
        errs.add("theme", "is invalid");
    }
    errs.check()?;
    sqlx::query(
        "UPDATE users SET name = COALESCE($2, name), theme = COALESCE($3, theme),
           updated_at = now() AT TIME ZONE 'UTC' WHERE id = $1",
    )
    .bind(u.user_id)
    .bind(b.name.map(|n| n.trim().to_string()))
    .bind(b.theme)
    .execute(&st.pool)
    .await?;
    Ok(Json(user_json(&st, u.user_id, Some(&u.token)).await?))
}

async fn password_ok(st: &AppState, user_id: i64, pw: &str) -> Result<bool, ApiError> {
    let hash: Option<String> = sqlx::query_scalar("SELECT password_hash FROM users WHERE id = $1")
        .bind(user_id)
        .fetch_one(&st.pool)
        .await?;
    Ok(crypto::verify_password(pw.to_string(), hash).await)
}

#[derive(Deserialize)]
struct ChangeEmail {
    email: String,
    password: String,
}

async fn change_email(
    State(st): State<AppState>,
    AnyUser(u): AnyUser,
    Json(b): Json<ChangeEmail>,
) -> ApiResult {
    if !st
        .web
        .limiter
        .check(&format!("email-change:user:{}", u.user_id), 2, 3600)
    {
        return Err(rate_limited());
    }
    let email = b.email.trim().to_string();
    let mut errs = Errors::default();
    if !valid_email(&email) {
        errs.add("email", "has invalid format");
    } else if email.eq_ignore_ascii_case(&u.email) {
        errs.add("email", "can't be the same");
    } else if sqlx::query_scalar::<_, bool>("SELECT EXISTS (SELECT 1 FROM users WHERE email = $1)")
        .bind(&email)
        .fetch_one(&st.pool)
        .await?
    {
        errs.add("email", "has already been taken");
    }
    if !password_ok(&st, u.user_id, &b.password).await? {
        errs.add("password", "is invalid");
    }
    errs.check()?;
    let verify = st.web.email_verification;
    sqlx::query(
        "UPDATE users SET previous_email = CASE WHEN $3 THEN email END, email = $2,
           email_verified = NOT $3, updated_at = now() AT TIME ZONE 'UTC' WHERE id = $1",
    )
    .bind(u.user_id)
    .bind(&email)
    .bind(verify)
    .execute(&st.pool)
    .await?;
    if verify {
        issue_code(&st, u.user_id, &email, u.name.as_deref()).await?;
    }
    Ok(Json(user_json(&st, u.user_id, Some(&u.token)).await?))
}

async fn cancel_email_change(State(st): State<AppState>, AnyUser(u): AnyUser) -> ApiResult {
    let res = sqlx::query(
        "UPDATE users SET email = previous_email, previous_email = NULL, email_verified = true,
           updated_at = now() AT TIME ZONE 'UTC'
         WHERE id = $1 AND previous_email IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM users o WHERE o.email = users.previous_email AND o.id <> users.id)",
    )
    .bind(u.user_id)
    .execute(&st.pool)
    .await?;
    if res.rows_affected() == 0 {
        return Err(ApiError::new(
            StatusCode::CONFLICT,
            "Could not cancel the email change",
        ));
    }
    sqlx::query("DELETE FROM email_activation_codes WHERE user_id = $1")
        .bind(u.user_id)
        .execute(&st.pool)
        .await?;
    Ok(Json(user_json(&st, u.user_id, Some(&u.token)).await?))
}

#[derive(Deserialize)]
struct ChangePassword {
    old_password: String,
    password: String,
    password_confirmation: Option<String>,
}

async fn change_password(
    State(st): State<AppState>,
    AnyUser(u): AnyUser,
    Json(b): Json<ChangePassword>,
) -> ApiResult {
    if !st
        .web
        .limiter
        .check(&format!("password-change:user:{}", u.user_id), 5, 3600)
    {
        return Err(rate_limited());
    }
    let mut errs = Errors::default();
    if !password_ok(&st, u.user_id, &b.old_password).await? {
        errs.add("old_password", "is invalid");
    }
    check_password(
        &mut errs,
        "password",
        &b.password,
        u.name.as_deref().unwrap_or(""),
        &u.email,
    )
    .await;
    if b.password_confirmation
        .as_deref()
        .is_some_and(|c| c != b.password)
    {
        errs.add("password_confirmation", "does not match confirmation");
    }
    if b.old_password == b.password {
        errs.add("password", "is too weak");
    }
    errs.check()?;
    let hash = crypto::hash_password(b.password).await?;
    sqlx::query(
        "UPDATE users SET password_hash = $2, updated_at = now() AT TIME ZONE 'UTC' WHERE id = $1",
    )
    .bind(u.user_id)
    .bind(hash)
    .execute(&st.pool)
    .await?;
    // CE logs out every other session after a password change.
    sqlx::query("DELETE FROM user_sessions WHERE user_id = $1 AND id <> $2")
        .bind(u.user_id)
        .bind(u.session_id)
        .execute(&st.pool)
        .await?;
    Ok(Json(json!({ "ok": true })))
}

#[derive(Deserialize)]
struct DeleteMe {
    password: Option<String>,
}

/// CE `Auth.delete_user`: the personal (not set up) team goes with its sites; for set-up
/// teams the user must not be the only owner.
async fn delete_me(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Json(b): Json<DeleteMe>,
) -> Result<Response, ApiError> {
    let has_pw: bool =
        sqlx::query_scalar("SELECT password_hash IS NOT NULL FROM users WHERE id = $1")
            .bind(u.user_id)
            .fetch_one(&st.pool)
            .await?;
    if has_pw && !password_ok(&st, u.user_id, b.password.as_deref().unwrap_or("")).await? {
        return Err(ApiError::field("password", "is invalid"));
    }
    let owned: Vec<(i64, String, bool, i64)> = sqlx::query_as(
        "SELECT t.id, t.name, t.setup_complete,
                (SELECT count(*) FROM team_memberships o WHERE o.team_id = t.id AND o.role = 'owner')
         FROM teams t JOIN team_memberships tm ON tm.team_id = t.id
         WHERE tm.user_id = $1 AND tm.role = 'owner'",
    )
    .bind(u.user_id)
    .fetch_all(&st.pool)
    .await?;
    if let Some((_, name, _, _)) = owned
        .iter()
        .find(|(_, _, setup, owners)| *setup && *owners <= 1)
    {
        return Err(ApiError::new(
            StatusCode::CONFLICT,
            format!("You are the only owner of \"{name}\" team. Transfer ownership or delete the team first."),
        ));
    }
    let personal: Vec<i64> = owned
        .iter()
        .filter(|(_, _, setup, owners)| !*setup && *owners <= 1)
        .map(|t| t.0)
        .collect();
    for team_id in personal {
        teams::delete_team(&st, team_id).await?;
    }
    sqlx::query("DELETE FROM users WHERE id = $1")
        .bind(u.user_id)
        .execute(&st.pool)
        .await?;
    Ok(with_cookies(
        vec![clear_cookie(&st.web, SESSION_COOKIE)],
        json!({ "ok": true }),
    ))
}

// ---------- email verification ----------

async fn issue_code(
    st: &AppState,
    user_id: i64,
    email: &str,
    name: Option<&str>,
) -> Result<(), ApiError> {
    let code = format!("{}", 1000 + rand::random::<u16>() % 9000);
    sqlx::query(
        "INSERT INTO email_activation_codes (user_id, code, issued_at) VALUES ($1, $2, now() AT TIME ZONE 'UTC')
         ON CONFLICT (user_id) DO UPDATE SET code = EXCLUDED.code, issued_at = EXCLUDED.issued_at",
    )
    .bind(user_id)
    .bind(&code)
    .execute(&st.pool)
    .await?;
    pl_mail::enqueue(
        &st.pool,
        &pl_mail::templates::activation(&st.web.mail_ctx(), email, name, &code),
    )
    .await?;
    Ok(())
}

#[derive(Deserialize)]
struct CodeBody {
    code: String,
    #[serde(default)]
    remember_device: bool,
}

async fn verify_email(
    State(st): State<AppState>,
    AnyUser(u): AnyUser,
    Json(b): Json<CodeBody>,
) -> ApiResult {
    if !st
        .web
        .limiter
        .check(&format!("activation:user:{}", u.user_id), 10, 60)
    {
        return Err(rate_limited());
    }
    let row: Option<(i64, bool)> = sqlx::query_as(
        "SELECT id, issued_at < now() AT TIME ZONE 'UTC' - interval '4 hours'
         FROM email_activation_codes WHERE user_id = $1 AND code = $2",
    )
    .bind(u.user_id)
    .bind(b.code.trim())
    .fetch_optional(&st.pool)
    .await?;
    match row {
        None => Err(ApiError::field("code", "Incorrect activation code")),
        Some((_, true)) => Err(ApiError::field(
            "code",
            "Code is expired, please request another one",
        )),
        Some((id, false)) => {
            let first_verification: bool = sqlx::query_scalar(
                "UPDATE users SET email_verified = true, previous_email = NULL WHERE id = $1
                 RETURNING (SELECT previous_email IS NULL FROM users WHERE id = $1)",
            )
            .bind(u.user_id)
            .fetch_one(&st.pool)
            .await?;
            sqlx::query("DELETE FROM email_activation_codes WHERE id = $1")
                .bind(id)
                .execute(&st.pool)
                .await?;
            if first_verification {
                let _ = pl_mail::enqueue(
                    &st.pool,
                    &pl_mail::templates::welcome(&st.web.mail_ctx(), &u.email, u.name.as_deref()),
                )
                .await;
            }
            Ok(Json(user_json(&st, u.user_id, Some(&u.token)).await?))
        }
    }
}

async fn resend_code(State(st): State<AppState>, AnyUser(u): AnyUser) -> ApiResult {
    if !st
        .web
        .limiter
        .check(&format!("activation-request:user:{}", u.user_id), 5, 3600)
    {
        return Err(rate_limited());
    }
    if u.email_verified {
        return Ok(Json(json!({ "ok": true, "already_verified": true })));
    }
    issue_code(&st, u.user_id, &u.email, u.name.as_deref()).await?;
    Ok(Json(json!({ "ok": true })))
}

// ---------- password reset ----------

#[derive(Deserialize)]
struct ResetRequest {
    email: String,
}

/// Always answers ok, so it can't be used to find accounts.
async fn reset_request(
    State(st): State<AppState>,
    ClientIp(ip): ClientIp,
    Json(b): Json<ResetRequest>,
) -> ApiResult {
    if !st.web.limiter.check(&format!("reset:ip:{ip}"), 5, 60) {
        return Err(rate_limited());
    }
    let email = b.email.trim().to_string();
    let row: Option<(String, Option<String>)> =
        sqlx::query_as("SELECT email::text, password_hash FROM users WHERE email = $1")
            .bind(&email)
            .fetch_optional(&st.pool)
            .await?;
    if let Some((email, hash)) = row {
        // Binding the token to the current hash makes it single use.
        let fp = crypto::b64url(&sha2_short(hash.as_deref().unwrap_or("")));
        let token = crypto::sign(
            &st.secret_key_base,
            "password-reset",
            &json!({ "email": email, "fp": fp, "exp": now() + 30 * 60 }),
        );
        let link = format!("{}/password/reset?token={token}", st.web.base_url);
        pl_mail::enqueue(
            &st.pool,
            &pl_mail::templates::password_reset(&st.web.mail_ctx(), &email, &link),
        )
        .await?;
    }
    Ok(Json(json!({ "ok": true })))
}

fn sha2_short(s: &str) -> Vec<u8> {
    use sha2::Digest;
    sha2::Sha256::digest(s.as_bytes())[..12].to_vec()
}

#[derive(Deserialize)]
struct ResetConfirm {
    token: String,
    password: String,
}

async fn reset_confirm(State(st): State<AppState>, Json(b): Json<ResetConfirm>) -> ApiResult {
    let invalid = || {
        ApiError::new(
            StatusCode::BAD_REQUEST,
            "Your token has expired. Please request another password reset link.",
        )
    };
    let v = crypto::verify(&st.secret_key_base, "password-reset", &b.token, now())
        .ok_or_else(invalid)?;
    let email = v["email"].as_str().unwrap_or("");
    let row: Option<(i64, Option<String>, Option<String>)> =
        sqlx::query_as("SELECT id, password_hash, name FROM users WHERE email = $1")
            .bind(email)
            .fetch_optional(&st.pool)
            .await?;
    let (user_id, hash, name) = row.ok_or_else(invalid)?;
    if v["fp"].as_str() != Some(&crypto::b64url(&sha2_short(hash.as_deref().unwrap_or("")))) {
        return Err(invalid());
    }
    let mut errs = Errors::default();
    check_password(
        &mut errs,
        "password",
        &b.password,
        name.as_deref().unwrap_or(""),
        email,
    )
    .await;
    errs.check()?;
    let hash = crypto::hash_password(b.password).await?;
    sqlx::query("UPDATE users SET password_hash = $2, email_verified = true, updated_at = now() AT TIME ZONE 'UTC' WHERE id = $1")
        .bind(user_id).bind(hash).execute(&st.pool).await?;
    sqlx::query("DELETE FROM user_sessions WHERE user_id = $1")
        .bind(user_id)
        .execute(&st.pool)
        .await?;
    Ok(Json(json!({ "ok": true })))
}

// ---------- session list ----------

async fn list_sessions(State(st): State<AppState>, AnyUser(u): AnyUser) -> ApiResult {
    let rows: Vec<(
        i64,
        String,
        time::PrimitiveDateTime,
        time::PrimitiveDateTime,
    )> = sqlx::query_as(
        "SELECT id, device, last_used_at, inserted_at FROM user_sessions
         WHERE user_id = $1 AND timeout_at > now() AT TIME ZONE 'UTC' ORDER BY last_used_at DESC",
    )
    .bind(u.user_id)
    .fetch_all(&st.pool)
    .await?;
    Ok(Json(json!(rows
        .into_iter()
        .map(|(id, device, last, ins)| json!({
            "id": id, "device": device, "last_used_at": iso(last), "inserted_at": iso(ins),
            "current": id == u.session_id,
        }))
        .collect::<Vec<_>>())))
}

pub fn iso(t: time::PrimitiveDateTime) -> String {
    t.assume_utc()
        .format(&time::format_description::well_known::Rfc3339)
        .unwrap_or_default()
}

async fn revoke_other_sessions(State(st): State<AppState>, AnyUser(u): AnyUser) -> ApiResult {
    let n = sqlx::query("DELETE FROM user_sessions WHERE user_id = $1 AND id <> $2")
        .bind(u.user_id)
        .bind(u.session_id)
        .execute(&st.pool)
        .await?
        .rows_affected();
    Ok(Json(json!({ "revoked": n })))
}

async fn revoke_session(
    State(st): State<AppState>,
    AnyUser(u): AnyUser,
    Path(id): Path<i64>,
) -> ApiResult {
    let n = sqlx::query("DELETE FROM user_sessions WHERE user_id = $1 AND id = $2")
        .bind(u.user_id)
        .bind(id)
        .execute(&st.pool)
        .await?
        .rows_affected();
    if n == 0 {
        return Err(ApiError::not_found());
    }
    Ok(Json(json!({ "revoked": n })))
}

// ---------- API keys ----------

async fn list_keys(State(st): State<AppState>, CurrentUser(u): CurrentUser) -> ApiResult {
    let rows: Vec<(
        i64,
        String,
        String,
        Vec<String>,
        Option<String>,
        time::PrimitiveDateTime,
    )> = sqlx::query_as(
        "SELECT k.id, k.name, k.key_prefix, k.scopes, t.identifier::text, k.inserted_at
         FROM api_keys k LEFT JOIN teams t ON t.id = k.team_id WHERE k.user_id = $1 ORDER BY k.id",
    )
    .bind(u.user_id)
    .fetch_all(&st.pool)
    .await?;
    Ok(Json(json!(rows.into_iter().map(|(id, name, prefix, scopes, team, ins)| json!({
        "id": id, "name": name, "key_prefix": prefix, "scopes": scopes, "team": team, "inserted_at": iso(ins),
    })).collect::<Vec<_>>())))
}

#[derive(Deserialize)]
struct CreateKey {
    name: String,
    /// Team identifier (uuid). Keys made in a team only reach that team's sites, as in CE.
    team: Option<String>,
}

async fn create_key(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Json(b): Json<CreateKey>,
) -> ApiResult {
    let name = b.name.trim();
    if name.is_empty() {
        return Err(ApiError::field("name", "can't be blank"));
    }
    let team_id = match b.team.as_deref() {
        None => None,
        Some(ident) => Some(
            teams::member_team_id(&st.pool, u.user_id, ident)
                .await?
                .ok_or_else(ApiError::not_found)?,
        ),
    };
    let key = auth::create_api_key(&st.pool, &st.secret_key_base, u.user_id, team_id, name).await?;
    Ok(Json(
        json!({ "key": key, "key_prefix": &key[..6], "name": name }),
    ))
}

async fn delete_key(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(id): Path<i64>,
) -> ApiResult {
    let n = sqlx::query("DELETE FROM api_keys WHERE id = $1 AND user_id = $2")
        .bind(id)
        .bind(u.user_id)
        .execute(&st.pool)
        .await?
        .rows_affected();
    if n == 0 {
        return Err(ApiError::not_found());
    }
    Ok(Json(json!({ "ok": true })))
}

// ---------- TOTP ----------

async fn load_secret(
    st: &AppState,
    user_id: i64,
) -> Result<(Option<Vec<u8>>, Option<time::PrimitiveDateTime>), ApiError> {
    let (enc, last): (Option<Vec<u8>>, Option<time::PrimitiveDateTime>) =
        sqlx::query_as("SELECT totp_secret, totp_last_used_at FROM users WHERE id = $1")
            .bind(user_id)
            .fetch_one(&st.pool)
            .await?;
    Ok((enc.and_then(|e| st.web.vault.decrypt(&e)), last))
}

/// Checks a code and records its use (CE `validate_code`, one use per window).
async fn check_totp(st: &AppState, user_id: i64, code: &str) -> Result<bool, ApiError> {
    let (secret, last) = load_secret(st, user_id).await?;
    let Some(secret) = secret else {
        return Ok(false);
    };
    let since = last.map(|t| t.assume_utc().unix_timestamp());
    if !crypto::totp_valid(&secret, code, now(), since) {
        return Ok(false);
    }
    sqlx::query("UPDATE users SET totp_last_used_at = now() AT TIME ZONE 'UTC' WHERE id = $1")
        .bind(user_id)
        .execute(&st.pool)
        .await?;
    Ok(true)
}

async fn totp_setup(State(st): State<AppState>, CurrentUser(u): CurrentUser) -> ApiResult {
    if !st
        .web
        .limiter
        .check(&format!("totp-setup:user:{}", u.user_id), 10, 60)
    {
        return Err(rate_limited());
    }
    if !u.email_verified {
        return Err(ApiError::new(
            StatusCode::FORBIDDEN,
            "Please verify your email address first",
        ));
    }
    if u.totp_enabled {
        return Err(ApiError::new(
            StatusCode::CONFLICT,
            "Two-Factor Authentication is already enabled",
        ));
    }
    let secret = crypto::random_bytes::<20>();
    sqlx::query("UPDATE users SET totp_secret = $2, totp_token = NULL, totp_last_used_at = NULL WHERE id = $1")
        .bind(u.user_id)
        .bind(st.web.vault.encrypt(&secret))
        .execute(&st.pool)
        .await?;
    Ok(Json(
        json!({ "secret": crypto::base32(&secret), "otpauth_uri": crypto::otpauth_uri(&u.email, &secret) }),
    ))
}

async fn new_recovery_codes(st: &AppState, user_id: i64) -> Result<Vec<String>, ApiError> {
    let mut codes = std::collections::BTreeSet::new();
    while codes.len() < 10 {
        codes.insert(crypto::recovery_code());
    }
    let codes: Vec<String> = codes.into_iter().collect();
    let c2 = codes.clone();
    let digests: Vec<Vec<u8>> = tokio::task::spawn_blocking(move || {
        c2.iter()
            .map(|c| bcrypt::hash(c, crypto::BCRYPT_COST).map(|h| h.into_bytes()))
            .collect::<Result<Vec<_>, _>>()
    })
    .await??;
    let mut tx = st.pool.begin().await?;
    sqlx::query("DELETE FROM totp_recovery_codes WHERE user_id = $1")
        .bind(user_id)
        .execute(&mut *tx)
        .await?;
    sqlx::query(
        "INSERT INTO totp_recovery_codes (user_id, code_digest, inserted_at)
         SELECT $1, d, now() AT TIME ZONE 'UTC' FROM unnest($2::bytea[]) d",
    )
    .bind(user_id)
    .bind(&digests)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(codes)
}

async fn totp_enable(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Json(b): Json<CodeBody>,
) -> ApiResult {
    if u.totp_enabled {
        return Err(ApiError::new(
            StatusCode::CONFLICT,
            "Two-Factor Authentication is already enabled",
        ));
    }
    if !check_totp(&st, u.user_id, &b.code).await? {
        return Err(ApiError::field(
            "code",
            "The provided code is invalid. Please try again",
        ));
    }
    let token = crypto::b64url(&crypto::random_bytes::<32>());
    sqlx::query("UPDATE users SET totp_enabled = true, totp_token = $2 WHERE id = $1")
        .bind(u.user_id)
        .bind(token)
        .execute(&st.pool)
        .await?;
    let codes = new_recovery_codes(&st, u.user_id).await?;
    let _ = pl_mail::enqueue(
        &st.pool,
        &pl_mail::templates::two_factor_enabled(&st.web.mail_ctx(), &u.email, u.name.as_deref()),
    )
    .await;
    Ok(Json(json!({ "recovery_codes": codes })))
}

#[derive(Deserialize)]
struct PasswordBody {
    password: String,
}

async fn totp_disable(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Json(b): Json<PasswordBody>,
) -> ApiResult {
    if !password_ok(&st, u.user_id, &b.password).await? {
        return Err(ApiError::field("password", "Incorrect password provided"));
    }
    sqlx::query(
        "UPDATE users SET totp_enabled = false, totp_secret = NULL, totp_token = NULL, totp_last_used_at = NULL WHERE id = $1",
    )
    .bind(u.user_id).execute(&st.pool).await?;
    sqlx::query("DELETE FROM totp_recovery_codes WHERE user_id = $1")
        .bind(u.user_id)
        .execute(&st.pool)
        .await?;
    let _ = pl_mail::enqueue(
        &st.pool,
        &pl_mail::templates::two_factor_disabled(&st.web.mail_ctx(), &u.email, u.name.as_deref()),
    )
    .await;
    Ok(Json(json!({ "ok": true })))
}

async fn totp_recovery_codes(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Json(b): Json<PasswordBody>,
) -> ApiResult {
    if !u.totp_enabled {
        return Err(ApiError::new(
            StatusCode::CONFLICT,
            "Two-Factor Authentication is not enabled",
        ));
    }
    if !password_ok(&st, u.user_id, &b.password).await? {
        return Err(ApiError::field("password", "Incorrect password provided"));
    }
    Ok(Json(
        json!({ "recovery_codes": new_recovery_codes(&st, u.user_id).await? }),
    ))
}

fn pending_2fa_user(st: &AppState, headers: &HeaderMap) -> Result<i64, ApiError> {
    cookie(headers, TWO_FA_COOKIE)
        .and_then(|t| crypto::verify(&st.secret_key_base, "2fa-login", &t, now()))
        .and_then(|v| v["uid"].as_i64())
        .ok_or_else(|| {
            ApiError::new(
                StatusCode::UNAUTHORIZED,
                "Your login has expired. Please log in again.",
            )
        })
}

async fn finish_2fa(
    st: &AppState,
    user_id: i64,
    ua: &str,
    remember: bool,
) -> Result<Response, ApiError> {
    let mut cookies = start_session(st, user_id, ua).await?;
    if remember {
        let tt: Option<String> = sqlx::query_scalar("SELECT totp_token FROM users WHERE id = $1")
            .bind(user_id)
            .fetch_one(&st.pool)
            .await?;
        let days = 30;
        let t = crypto::sign(
            &st.secret_key_base,
            "2fa-remember",
            &json!({ "uid": user_id, "tt": tt, "exp": now() + days * 86400 }),
        );
        cookies.push(set_cookie(&st.web, REMEMBER_2FA_COOKIE, &t, days * 86400));
    }
    let token = crypto::b64url_decode(cookies[0].1.split(['=', ';']).nth(1).unwrap_or(""))
        .unwrap_or_default();
    Ok(with_cookies(
        cookies,
        user_json(st, user_id, Some(&token)).await?,
    ))
}

async fn totp_verify(
    State(st): State<AppState>,
    UserAgent(ua): UserAgent,
    headers: HeaderMap,
    Json(b): Json<CodeBody>,
) -> Result<Response, ApiError> {
    let user_id = pending_2fa_user(&st, &headers)?;
    if !st.web.limiter.check(&format!("2fa:user:{user_id}"), 5, 60) {
        return Err(rate_limited());
    }
    if !check_totp(&st, user_id, &b.code).await? {
        return Err(ApiError::field(
            "code",
            "The provided code is invalid. Please try again",
        ));
    }
    finish_2fa(&st, user_id, &ua, b.remember_device).await
}

async fn totp_recovery(
    State(st): State<AppState>,
    UserAgent(ua): UserAgent,
    headers: HeaderMap,
    Json(b): Json<CodeBody>,
) -> Result<Response, ApiError> {
    let user_id = pending_2fa_user(&st, &headers)?;
    if !st.web.limiter.check(&format!("2fa:user:{user_id}"), 5, 60) {
        return Err(rate_limited());
    }
    let code = b.code.trim().to_uppercase();
    let rows: Vec<(i64, Vec<u8>)> =
        sqlx::query_as("SELECT id, code_digest FROM totp_recovery_codes WHERE user_id = $1")
            .bind(user_id)
            .fetch_all(&st.pool)
            .await?;
    let matched = tokio::task::spawn_blocking(move || {
        if code.len() != 10 {
            return None;
        }
        rows.into_iter()
            .find(|(_, d)| {
                std::str::from_utf8(d)
                    .ok()
                    .is_some_and(|h| bcrypt::verify(&code, h).unwrap_or(false))
            })
            .map(|r| r.0)
    })
    .await?;
    let Some(id) = matched else {
        return Err(ApiError::field(
            "code",
            "The provided recovery code is invalid. Please try another one",
        ));
    };
    sqlx::query("DELETE FROM totp_recovery_codes WHERE id = $1")
        .bind(id)
        .execute(&st.pool)
        .await?;
    finish_2fa(&st, user_id, &ua, false).await
}

/// Helper for other modules: the session user's JSON.
#[allow(dead_code)]
pub async fn current_user_json(st: &AppState, u: &SessionUser) -> Result<Value, ApiError> {
    user_json(st, u.user_id, Some(&u.token)).await
}

/// `GET /avatar/:hash`: CE's AvatarController, a proxy for Gravatar so browsers never talk to it.
async fn avatar(Path(hash): Path<String>) -> Response {
    if hash.len() != 32 || !hash.bytes().all(|b| b.is_ascii_hexdigit()) {
        return StatusCode::NOT_FOUND.into_response();
    }
    let url = format!("https://www.gravatar.com/avatar/{hash}?s=150&d=identicon");
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(10))
        .build();
    let Ok(client) = client else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    let Ok(resp) = client.get(url).send().await else {
        return StatusCode::BAD_GATEWAY.into_response();
    };
    let status = StatusCode::from_u16(resp.status().as_u16()).unwrap_or(StatusCode::BAD_GATEWAY);
    let mut headers = HeaderMap::new();
    for name in ["content-type", "cache-control", "expires"] {
        if let Some(v) = resp.headers().get(name).and_then(|v| v.to_str().ok()) {
            if let Ok(v) = v.parse() {
                headers.insert(name, v);
            }
        }
    }
    match resp.bytes().await {
        Ok(body) => (status, headers, body).into_response(),
        Err(_) => StatusCode::BAD_GATEWAY.into_response(),
    }
}
