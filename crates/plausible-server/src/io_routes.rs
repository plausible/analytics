//! Import/export HTTP routes over `pl_io` (CE: `/:domain/settings/imports-exports`,
//! `CSVImport`/`CSVExport` LiveViews, `GoogleAnalyticsController`, `forget_import`).
//! Shapes are the ones agreed with the UI (`ui/src/lib/api.ts`).

use std::sync::OnceLock;

use axum::body::Body;
use axum::extract::{DefaultBodyLimit, Multipart, Path, Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Redirect, Response};
use axum::routing::{delete, get, post};
use axum::{Json, Router};
use pl_db::sqlx;
use pl_io::workers::IoConfig;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::access::{self, Role, SiteAccess};
use crate::api::AppState;
use crate::crypto;
use crate::web::{self, ApiError, ApiResult, CurrentUser};

const GA4_COOKIE: &str = "pl_ga4";
const GA4_COOKIE_SECS: i64 = 600;
/// CE caps each uploaded CSV at 1 GB; 11 files plus multipart overhead.
const UPLOAD_LIMIT: usize = 11 * 1_000_000_000 + 1_000_000;

pub(crate) fn io_cfg() -> &'static IoConfig {
    static CFG: OnceLock<IoConfig> = OnceLock::new();
    CFG.get_or_init(IoConfig::from_env)
}

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/sites/{domain}/imports", get(list_imports))
        .route(
            "/api/sites/{domain}/imports/csv",
            post(import_csv).layer(DefaultBodyLimit::max(UPLOAD_LIMIT)),
        )
        .route("/api/sites/{domain}/imports/{id}", delete(delete_import))
        .route(
            "/api/sites/{domain}/imports/ga4/authorize",
            post(ga4_authorize),
        )
        .route(
            "/api/sites/{domain}/imports/ga4/properties",
            get(ga4_properties),
        )
        .route("/api/sites/{domain}/imports/ga4", post(ga4_import))
        .route("/auth/google/callback", get(google_callback))
        .route("/api/sites/{domain}/exports", post(start_export))
        .route("/api/sites/{domain}/exports/latest", get(latest_export))
        .route(
            "/api/sites/{domain}/exports/latest/download",
            get(download_export),
        )
}

/// CE lets site owners and admins manage imports and exports.
async fn guard(st: &AppState, u: &web::SessionUser, domain: &str) -> Result<SiteAccess, ApiError> {
    access::require(st, u, domain, Role::Admin).await
}

/// `{"error": "<code>"}`; the UI maps codes to its own messages.
fn code(status: StatusCode, code: &str) -> ApiError {
    ApiError::new(status, code)
}

async fn list_imports(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = guard(&st, &u, &domain).await?;
    type Row = (i64, String, Option<String>, time::Date, time::Date, String);
    let rows: Vec<Row> = sqlx::query_as(
        "SELECT id, source, label, start_date, end_date, status FROM site_imports
         WHERE site_id = $1 ORDER BY inserted_at DESC, id DESC",
    )
    .bind(a.site.id)
    .fetch_all(&st.pool)
    .await?;
    let counts: std::collections::HashMap<i64, i64> =
        pl_io::import::imported_pageview_counts(&st.pool, a.site.id)
            .await?
            .into_iter()
            .collect();
    let out: Vec<Value> = rows
        .into_iter()
        .map(|(id, source, label, start, end, status)| {
            let src = pl_io::import::Source::parse(&source);
            json!({
                "id": id,
                "source": source,
                "label": src.map(|s| pl_io::import::display_label(s, label.as_deref())).unwrap_or(source.clone()),
                "start_date": start.to_string(),
                "end_date": end.to_string(),
                "status": status,
                "progress": Value::Null,
                "pageviews": counts.get(&id).copied(),
                "error": if status == "failed" { Value::from("The import failed. Its data was removed.") } else { Value::Null },
            })
        })
        .collect();
    Ok(Json(Value::Array(out)))
}

async fn import_csv(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    mut mp: Multipart,
) -> ApiResult {
    let a = guard(&st, &u, &domain).await?;
    let cfg = io_cfg();
    let dir = pl_io::import::local_dir(&cfg.data_dir, a.site.id);
    tokio::fs::create_dir_all(&dir).await?;
    let mut files = Vec::new();
    while let Some(mut field) = mp
        .next_field()
        .await
        .map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e.to_string()))?
    {
        let Some(name) = field.file_name().map(|n| {
            // keep only the base name a browser sends
            n.rsplit(['/', '\\']).next().unwrap_or(n).to_string()
        }) else {
            continue;
        };
        let rand: [u8; 8] = crypto::random_bytes();
        let path = dir.join(format!(
            "{}-{}",
            crypto::b64url(&rand),
            name.replace(['/', '\\'], "_")
        ));
        let mut f = tokio::fs::File::create(&path).await?;
        let mut size = 0usize;
        while let Some(chunk) = field
            .chunk()
            .await
            .map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e.to_string()))?
        {
            size += chunk.len();
            if size > 1_000_000_000 {
                drop(f);
                let _ = tokio::fs::remove_file(&path).await;
                return Err(ApiError::field(
                    "files",
                    "is too large (max size is 1 gigabyte)",
                ));
            }
            tokio::io::AsyncWriteExt::write_all(&mut f, &chunk).await?;
        }
        tokio::io::AsyncWriteExt::flush(&mut f).await?;
        files.push(pl_io::import::Upload {
            filename: name,
            local_path: path,
        });
    }
    match pl_io::workers::start_csv_import(&st.pool, cfg, a.site.id, Some(u.user_id), files).await {
        Ok((id, (s, e), clamped)) => Ok(Json(json!({
            "import_id": id, "start_date": s.to_string(), "end_date": e.to_string(), "clamped": clamped
        }))),
        Err(pl_io::workers::StartImportError::Other(e)) => Err(ApiError::Internal(e)),
        Err(e) => Err(code(StatusCode::UNPROCESSABLE_ENTITY, e.code())),
    }
}

async fn delete_import(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, id)): Path<(String, i64)>,
) -> ApiResult {
    let a = guard(&st, &u, &domain).await?;
    if !pl_io::import::delete_import(&st.pool, a.site.id, id).await? {
        return Err(ApiError::not_found());
    }
    Ok(Json(json!({"ok": true})))
}

// ---------- Google Analytics 4 ----------

fn oauth() -> Result<&'static pl_io::ga4::OAuthClient, ApiError> {
    io_cfg()
        .google
        .as_ref()
        .ok_or_else(|| code(StatusCode::UNPROCESSABLE_ENTITY, "google_not_configured"))
}

fn now() -> i64 {
    time::OffsetDateTime::now_utc().unix_timestamp()
}

async fn ga4_authorize(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = guard(&st, &u, &domain).await?;
    let client = oauth()?;
    // CE: Phoenix.Token over [site_id, "import"], valid for 1 hour
    let state = crypto::sign(
        &st.secret_key_base,
        "google-oauth-state",
        &json!({"site_id": a.site.id, "domain": a.site.domain, "user_id": u.user_id, "context": "import", "exp": now() + 3600}),
    );
    Ok(Json(json!({"redirect_url": client.authorize_url(&state)})))
}

#[derive(Deserialize)]
struct CallbackParams {
    code: Option<String>,
    state: Option<String>,
    error: Option<String>,
}

async fn google_callback(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Query(p): Query<CallbackParams>,
) -> Result<Response, ApiError> {
    let claims = p
        .state
        .as_deref()
        .and_then(|s| crypto::verify(&st.secret_key_base, "google-oauth-state", s, now()))
        .ok_or_else(|| ApiError::new(StatusCode::BAD_REQUEST, "invalid_oauth_state"))?;
    let domain = claims["domain"].as_str().unwrap_or_default().to_string();
    if claims["user_id"].as_i64() != Some(u.user_id) {
        return Err(ApiError::forbidden());
    }
    if claims["context"] == "search-console" {
        // CE: `google_search_console_callback/4`, back to the integrations settings.
        let back = format!("/{domain}/settings/integrations");
        if let Some(e) = p.error.as_deref() {
            let why = match e {
                "access_denied" => "denied",
                "server_error" | "temporarily_unavailable" => "unavailable",
                _ => "error",
            };
            return Ok(Redirect::to(&format!("{back}?gsc={why}")).into_response());
        }
        let a = access::require(&st, &u, &domain, Role::Editor).await?;
        let code_ = p
            .code
            .ok_or_else(|| ApiError::new(StatusCode::BAD_REQUEST, "missing code"))?;
        let tokens = oauth()?.exchange_code(&code_).await?;
        crate::gsc::store_auth(&st, a.site.id, u.user_id, &tokens).await?;
        return Ok(Redirect::to(&format!("{back}?gsc=connected")).into_response());
    }
    let back = format!("/{domain}/settings/imports-exports");
    if p.error.is_some() {
        return Ok(Redirect::to(&format!("{back}?ga4=denied")).into_response());
    }
    let code_ = p
        .code
        .ok_or_else(|| ApiError::new(StatusCode::BAD_REQUEST, "missing code"))?;
    let tokens = oauth()?.exchange_code(&code_).await?;
    let payload = json!({"site_id": claims["site_id"], "user_id": u.user_id, "tokens": tokens});
    let sealed = crypto::b64url(&st.web.vault.encrypt(payload.to_string().as_bytes()));
    let (k, v) = web::set_cookie(&st.web, GA4_COOKIE, &sealed, GA4_COOKIE_SECS);
    Ok(([(k, v)], Redirect::to(&format!("{back}?ga4=pick"))).into_response())
}

fn ga4_tokens(
    st: &AppState,
    headers: &HeaderMap,
    site_id: i64,
    user_id: i64,
) -> Result<pl_io::ga4::Tokens, ApiError> {
    let expired = || code(StatusCode::UNAUTHORIZED, "ga4_session_expired");
    let raw = web::cookie(headers, GA4_COOKIE).ok_or_else(expired)?;
    let plain = crypto::b64url_decode(&raw)
        .and_then(|b| st.web.vault.decrypt(&b))
        .ok_or_else(expired)?;
    let v: Value = serde_json::from_slice(&plain).map_err(|_| expired())?;
    if v["site_id"].as_i64() != Some(site_id) || v["user_id"].as_i64() != Some(user_id) {
        return Err(expired());
    }
    serde_json::from_value(v["tokens"].clone()).map_err(|_| expired())
}

async fn ga4_properties(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    headers: HeaderMap,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = guard(&st, &u, &domain).await?;
    let tokens = ga4_tokens(&st, &headers, a.site.id, u.user_id)?;
    let token = oauth()?.fresh_access_token(&tokens).await?;
    let accounts = pl_io::ga4::list_properties(&token).await?;
    Ok(Json(json!({
        "accounts": accounts.into_iter().map(|(name, props)| json!({
            "name": name,
            "properties": props.into_iter().map(|(n, id)| json!({"name": n, "id": id})).collect::<Vec<_>>(),
        })).collect::<Vec<_>>()
    })))
}

#[derive(Deserialize)]
struct Ga4ImportBody {
    property: String,
}

async fn ga4_import(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    headers: HeaderMap,
    Path(domain): Path<String>,
    Json(b): Json<Ga4ImportBody>,
) -> Result<Response, ApiError> {
    let a = guard(&st, &u, &domain).await?;
    if !b.property.starts_with("properties/") {
        return Err(ApiError::field("property", "is invalid"));
    }
    let tokens = ga4_tokens(&st, &headers, a.site.id, u.user_id)?;
    let token = oauth()?.fresh_access_token(&tokens).await?;
    let first = pl_io::ga4::boundary_date(&token, &b.property, false).await?;
    let last = pl_io::ga4::boundary_date(&token, &b.property, true).await?;
    let (Some(first), Some(last)) = (first, last) else {
        return Err(code(StatusCode::UNPROCESSABLE_ENTITY, "no_time_window"));
    };
    let occupied = pl_io::import::occupied_ranges(&st.pool, a.site.id).await?;
    let cutoff = pl_io::import::cutoff_date(&st.pool, a.site.id).await?;
    let Some((s, e)) = pl_io::names::clamp_dates(&occupied, cutoff, first, last) else {
        return Err(code(StatusCode::UNPROCESSABLE_ENTITY, "no_time_window"));
    };
    let id = pl_io::ga4::start_import(
        &st.pool,
        a.site.id,
        Some(u.user_id),
        &b.property,
        s,
        e,
        &tokens,
    )
    .await
    .map_err(|err| match err {
        pl_io::import::NewImportError::ImportInProgress => {
            code(StatusCode::UNPROCESSABLE_ENTITY, "import_in_progress")
        }
        pl_io::import::NewImportError::Db(e) => ApiError::Internal(e),
    })?;
    let clear = web::clear_cookie(&st.web, GA4_COOKIE);
    Ok((
        [clear],
        Json(
            json!({"import_id": id, "start_date": s.to_string(), "end_date": e.to_string(),
                    "clamped": (s, e) != (first, last)}),
        ),
    )
        .into_response())
}

// ---------- exports ----------

async fn export_status_json(st: &AppState, domain: &str, site_id: i64) -> Result<Value, ApiError> {
    let s = pl_io::workers::export_status(&st.pool, io_cfg(), site_id).await?;
    let mut v = serde_json::to_value(&s)?;
    if s.status == "ready" {
        v["download_url"] = format!("/api/sites/{domain}/exports/latest/download").into();
    }
    Ok(v)
}

async fn start_export(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = guard(&st, &u, &domain).await?;
    let cfg = io_cfg();
    // CE deletes the previous export when a new one starts
    pl_io::workers::delete_local_export(cfg, a.site.id)?;
    match pl_io::workers::schedule_local_export(&st.pool, cfg, a.site.id, &u.email).await? {
        Some(_) => Ok(Json(
            export_status_json(&st, &a.site.domain, a.site.id).await?,
        )),
        None => Err(code(StatusCode::UNPROCESSABLE_ENTITY, "no_data")),
    }
}

async fn latest_export(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = guard(&st, &u, &domain).await?;
    Ok(Json(
        export_status_json(&st, &a.site.domain, a.site.id).await?,
    ))
}

async fn download_export(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> Result<Response, ApiError> {
    let a = guard(&st, &u, &domain).await?;
    let Some((path, name, size)) =
        pl_io::workers::local_export(&st.pool, io_cfg(), a.site.id).await?
    else {
        return Err(ApiError::not_found());
    };
    let file = tokio::fs::File::open(&path).await?;
    let stream = futures_util::stream::unfold(file, |mut f| async move {
        let mut buf = vec![0u8; 64 * 1024];
        match tokio::io::AsyncReadExt::read(&mut f, &mut buf).await {
            Ok(0) => None,
            Ok(n) => {
                buf.truncate(n);
                Some((Ok::<_, std::io::Error>(axum::body::Bytes::from(buf)), f))
            }
            Err(e) => Some((Err(e), f)),
        }
    });
    Ok((
        [
            (header::CONTENT_TYPE, "application/zip".to_string()),
            (header::CONTENT_LENGTH, size.to_string()),
            (
                header::CONTENT_DISPOSITION,
                pl_io::names::content_disposition(&name),
            ),
        ],
        Body::from_stream(stream),
    )
        .into_response())
}
