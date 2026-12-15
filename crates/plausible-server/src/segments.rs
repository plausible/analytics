//! Saved segments (`Plausible.Segments`, `Api.Internal.SegmentsController`):
//! `POST /api/:domain/segments`, `PATCH|DELETE /api/:domain/segments/:id`,
//! `GET /api/:domain/segments/:id/shared-links`, plus `GET /api/:domain/segments` (the list
//! CE renders into the dashboard page).

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::routing::{get, patch};
use axum::{Json, Router};
use pl_db::sqlx;
use serde_json::{json, Value};

use crate::access::{self, Role, SiteAccess};
use crate::api::AppState;
use crate::web::{ApiError, ApiResult, CurrentUser};

const MAX_SEGMENTS: i64 = 500;

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/{domain}/segments", get(list).post(create))
        .route("/api/{domain}/segments/{id}", patch(update).delete(remove))
        .route(
            "/api/{domain}/segments/{id}/shared-links",
            get(shared_links),
        )
}

/// `roles_with_personal_segments`: everyone but billing.
fn personal_ok(a: &SiteAccess) -> bool {
    a.role_name != "billing"
}

/// `roles_with_maybe_site_segments`.
fn site_ok(a: &SiteAccess) -> bool {
    a.role >= Role::Editor
}

fn forbidden(msg: &str) -> ApiError {
    ApiError::new(StatusCode::FORBIDDEN, msg)
}

fn bad(msg: impl Into<String>) -> ApiError {
    ApiError::new(StatusCode::BAD_REQUEST, msg)
}

const SELECT: &str = "SELECT jsonb_build_object('id', s.id, 'name', s.name, 'type', s.type,
    'segment_data', s.segment_data, 'owner_id', s.owner_id, 'owner_name', u.name,
    'inserted_at', to_char(s.inserted_at, 'YYYY-MM-DD\"T\"HH24:MI:SS'),
    'updated_at', to_char(s.updated_at, 'YYYY-MM-DD\"T\"HH24:MI:SS'))
    FROM segments s LEFT JOIN users u ON u.id = s.owner_id";

async fn one_json(st: &AppState, id: i64) -> Result<Value, ApiError> {
    Ok(sqlx::query_scalar(&format!("{SELECT} WHERE s.id = $1"))
        .bind(id)
        .fetch_one(&st.pool)
        .await?)
}

/// `Segment.changeset/2` + `validate_segment_data/3`; the first error as CE serializes it.
async fn validate(
    st: &AppState,
    a: &SiteAccess,
    name: Option<&Value>,
    data: Option<&Value>,
    required: bool,
) -> Result<(), ApiError> {
    match name {
        Some(Value::String(n)) if !n.is_empty() && n.len() <= 255 => {}
        Some(Value::String(n)) if n.len() > 255 => {
            return Err(bad("name should be at most 255 byte(s)"))
        }
        None if !required => {}
        _ => return Err(bad("name can't be blank")),
    }
    let Some(data) = data else {
        return if required {
            Err(bad("segment_data can't be blank"))
        } else {
            Ok(())
        };
    };
    let Some(obj) = data.as_object() else {
        return Err(bad("segment_data is invalid"));
    };
    if obj.keys().any(|k| k != "filters" && k != "labels") {
        return Err(bad(
            "segment_data must not contain any other property except \"filters\" and \"labels\"",
        ));
    }
    let filters = match obj.get("filters") {
        Some(Value::Array(f)) if !f.is_empty() => f,
        _ => {
            return Err(bad(
                "segment_data property \"filters\" must be an array with at least one member",
            ))
        }
    };
    if obj
        .get("labels")
        .is_some_and(|l| !l.is_object() && !l.is_null())
    {
        return Err(bad("segment_data property \"labels\" must be map or nil"));
    }
    if serde_json::to_vec(data).map(|v| v.len()).unwrap_or(0) > 5 * 1024 {
        return Err(bad("segment_data should be at most 5120 byte(s)"));
    }
    let goals = pl_stats::sql::load_goals(&st.pool, a.site.id).await?;
    crate::query_v2::validate_segment_filters(&goals, filters)
        .map_err(|m| bad(format!("segment_data {m}")))
}

async fn list(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    let rows: Vec<Value> = sqlx::query_scalar(&format!(
        "{SELECT} WHERE s.site_id = $1 AND (s.type = 'site' OR s.owner_id = $2)
         ORDER BY s.updated_at DESC, s.id DESC"
    ))
    .bind(a.site.id)
    .bind(u.user_id)
    .fetch_all(&st.pool)
    .await?;
    Ok(Json(json!(rows)))
}

async fn create(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<Value>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    let count: i64 = sqlx::query_scalar("SELECT count(*) FROM segments WHERE site_id = $1")
        .bind(a.site.id)
        .fetch_one(&st.pool)
        .await?;
    let ty = b.get("type").and_then(Value::as_str).unwrap_or("");
    if count >= MAX_SEGMENTS {
        return Err(forbidden("Segment limit reached"));
    }
    let allowed = (ty == "site" && site_ok(&a)) || (ty == "personal" && personal_ok(&a));
    if !allowed {
        return Err(forbidden("Not enough permissions to create segment"));
    }
    validate(&st, &a, b.get("name"), b.get("segment_data"), true).await?;
    let id: i64 = sqlx::query_scalar(
        "INSERT INTO segments (name, type, segment_data, site_id, owner_id, inserted_at, updated_at)
         VALUES ($1, $2::segment_type, $3, $4, $5, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')
         RETURNING id",
    )
    .bind(b["name"].as_str())
    .bind(ty)
    .bind(&b["segment_data"])
    .bind(a.site.id)
    .bind(u.user_id)
    .fetch_one(&st.pool)
    .await?;
    Ok(Json(one_json(&st, id).await?))
}

/// `Segments.get_one/4`: site segments and the user's own personal ones.
async fn get_one(st: &AppState, a: &SiteAccess, id: &str) -> Result<(i64, String), ApiError> {
    if !personal_ok(a) {
        return Err(forbidden("Not enough permissions"));
    }
    let not_found = || {
        ApiError::new(
            StatusCode::NOT_FOUND,
            format!("Segment not found with ID \"{id}\""),
        )
    };
    let n: i64 = id.parse().ok().filter(|n| *n > 0).ok_or_else(not_found)?;
    let row: Option<(i64, String)> = sqlx::query_as(
        "SELECT id, type::text FROM segments WHERE site_id = $1 AND id = $2
           AND (type = 'site' OR owner_id = $3)",
    )
    .bind(a.site.id)
    .bind(n)
    .bind(a.user_id)
    .fetch_optional(&st.pool)
    .await?;
    row.ok_or_else(not_found)
}

async fn update(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, id)): Path<(String, String)>,
    Json(b): Json<Value>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    let (id, ty) = get_one(&st, &a, &id).await.map_err(|e| match e {
        ApiError::Status(StatusCode::FORBIDDEN, _) => {
            forbidden("Not enough permissions to edit segment")
        }
        e => e,
    })?;
    let to_site = b.get("type").and_then(Value::as_str) == Some("site");
    let allowed = ((ty == "site" || to_site) && site_ok(&a))
        || (ty == "personal" && !to_site && personal_ok(&a));
    if !allowed {
        return Err(forbidden("Not enough permissions to edit segment"));
    }
    if let Some(t) = b.get("type") {
        if !matches!(t.as_str(), Some("site" | "personal")) {
            return Err(bad("type is invalid"));
        }
    }
    validate(&st, &a, b.get("name"), b.get("segment_data"), false).await?;
    // The editor becomes the owner (CE merges owner_id into the changeset).
    sqlx::query(
        "UPDATE segments SET name = coalesce($2, name), type = coalesce($3::segment_type, type),
           segment_data = coalesce($4, segment_data), owner_id = $5,
           updated_at = now() AT TIME ZONE 'UTC'
         WHERE id = $1",
    )
    .bind(id)
    .bind(b.get("name").and_then(Value::as_str))
    .bind(b.get("type").and_then(Value::as_str))
    .bind(b.get("segment_data"))
    .bind(u.user_id)
    .execute(&st.pool)
    .await?;
    Ok(Json(one_json(&st, id).await?))
}

async fn remove(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, id)): Path<(String, String)>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    let (id, ty) = get_one(&st, &a, &id).await.map_err(|e| match e {
        ApiError::Status(StatusCode::FORBIDDEN, _) => {
            forbidden("Not enough permissions to delete segment")
        }
        e => e,
    })?;
    let allowed = (ty == "site" && site_ok(&a)) || (ty == "personal" && personal_ok(&a));
    if !allowed {
        return Err(forbidden("Not enough permissions to delete segment"));
    }
    let body = one_json(&st, id).await?;
    sqlx::query("DELETE FROM segments WHERE id = $1")
        .bind(id)
        .execute(&st.pool)
        .await?;
    Ok(Json(body))
}

async fn shared_links(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, id)): Path<(String, String)>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    if !personal_ok(&a) {
        return Err(forbidden(
            "Not enough permissions to get related shared links",
        ));
    }
    let n: i64 = id.parse().ok().filter(|n| *n > 0).ok_or_else(|| {
        ApiError::new(
            StatusCode::NOT_FOUND,
            format!("Segment not found with ID \"{id}\""),
        )
    })?;
    let names: Vec<String> = sqlx::query_scalar(
        "SELECT name FROM shared_links WHERE segment_id = $1 AND site_id = $2 ORDER BY id",
    )
    .bind(n)
    .bind(a.site.id)
    .fetch_all(&st.pool)
    .await?;
    Ok(Json(json!(names)))
}
