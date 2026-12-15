//! Plugins API v1 (`/api/plugins/v1/*`, used by the WordPress plugin): Basic auth with a
//! site's plugin token; goals, shared links, custom props, tracker script configuration
//! and capabilities. Port of `PlausibleWeb.Plugins.API.*` and `Plausible.Plugins.API.*`.

use axum::extract::{Path, Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::{Json, Router};
use base64::Engine;
use pl_db::sqlx;
use serde_json::{json, Map, Value};
use sha2::Digest;
use std::collections::HashMap;

use crate::api::AppState;
use crate::crypto;
use crate::sites::{unique_violation, validate_goal, GoalBody, NOW};

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/plugins/v1/capabilities", get(capabilities))
        .route(
            "/api/plugins/v1/goals",
            get(list_goals).put(create_goals).delete(delete_goals),
        )
        .route(
            "/api/plugins/v1/goals/{id}",
            get(get_goal).delete(delete_goal),
        )
        .route(
            "/api/plugins/v1/shared_links",
            get(list_links).put(create_link),
        )
        .route("/api/plugins/v1/shared_links/{id}", get(get_link))
        .route(
            "/api/plugins/v1/custom_props",
            axum::routing::put(enable_props).delete(disable_props),
        )
        .route(
            "/api/plugins/v1/tracker_script_configuration",
            get(get_tracker).put(update_tracker),
        )
}

fn errors(status: StatusCode, details: Vec<String>) -> Response {
    (
        status,
        Json(json!({ "errors": details.into_iter().map(|d| json!({ "detail": d })).collect::<Vec<_>>() })),
    )
        .into_response()
}

fn unauthorized() -> Response {
    let mut r = errors(
        StatusCode::UNAUTHORIZED,
        vec!["Plugins API: unauthorized".into()],
    );
    r.headers_mut().insert(
        header::WWW_AUTHENTICATE,
        "Basic realm=\"Plugins API Access\"".parse().unwrap(),
    );
    r
}

fn not_found() -> Response {
    errors(
        StatusCode::NOT_FOUND,
        vec!["Plugins API: resource not found".into()],
    )
}

fn internal(e: impl std::fmt::Display) -> Response {
    tracing::error!(error = %e, "plugins api");
    errors(
        StatusCode::INTERNAL_SERVER_ERROR,
        vec!["Plugins API: Internal server error".into()],
    )
}

#[derive(Clone)]
struct Authorized {
    site_id: i64,
    domain: String,
}

/// `AuthorizePluginsAPI`: `Authorization: Basic base64(user:token)` (or just the token).
async fn authorize(st: &AppState, headers: &HeaderMap) -> Option<Authorized> {
    let enc = headers
        .get(header::AUTHORIZATION)?
        .to_str()
        .ok()?
        .strip_prefix("Basic ")?;
    let dec = base64::engine::general_purpose::STANDARD
        .decode(enc.trim())
        .ok()?;
    let dec = String::from_utf8(dec).ok()?;
    let token = match dec.split_once(':') {
        Some((_, t)) => t.to_string(),
        None => dec,
    };
    let hash = sha2::Sha256::digest(token.as_bytes()).to_vec();
    let row: Option<(String, i64, String)> = sqlx::query_as(
        "SELECT t.id::text, s.id, s.domain FROM plugins_api_tokens t JOIN sites s ON s.id = t.site_id
         WHERE t.token_hash = $1",
    )
    .bind(&hash)
    .fetch_optional(&st.pool)
    .await
    .ok()?;
    let (id, site_id, domain) = row?;
    // Tokens.update_last_seen: at most every 5 minutes.
    let _ = sqlx::query(&format!(
        "UPDATE plugins_api_tokens SET last_used_at = {NOW}
         WHERE id::text = $1 AND (last_used_at IS NULL OR last_used_at < {NOW} - interval '5 minutes')"
    ))
    .bind(&id)
    .execute(&st.pool)
    .await;
    Some(Authorized { site_id, domain })
}

macro_rules! auth {
    ($st:expr, $h:expr) => {
        match authorize(&$st, &$h).await {
            Some(a) => a,
            None => return unauthorized(),
        }
    };
}

// ---------- pagination (Plausible.Pagination: id-desc cursors, limit 10, max 100) ----------

struct Page {
    limit: i64,
    after: Option<i64>,
    before: Option<i64>,
}

fn page_params(st: &AppState, p: &HashMap<String, String>) -> Result<Page, Response> {
    let bad = || errors(StatusCode::BAD_REQUEST, vec!["Bad request".into()]);
    let cursor = |k: &str| -> Result<Option<i64>, Response> {
        match p.get(k) {
            None => Ok(None),
            Some(c) => crypto::verify(&st.secret_key_base, "pagination cursor", c, 0)
                .and_then(|v| v.get("id").and_then(Value::as_i64))
                .map(Some)
                .ok_or_else(bad),
        }
    };
    let limit = match p.get("limit").map(|l| l.parse::<i64>()) {
        Some(Ok(l)) if (1..=100).contains(&l) => l,
        Some(Err(_)) => return Err(bad()),
        _ => 10,
    };
    Ok(Page {
        limit,
        after: cursor("after")?,
        before: cursor("before")?,
    })
}

fn sign_cursor(st: &AppState, id: i64) -> String {
    crypto::sign(
        &st.secret_key_base,
        "pagination cursor",
        &json!({ "id": id, "exp": i64::MAX }),
    )
}

/// Rows of `table` for the site, newest id first, as Paginator pages them, plus the
/// `meta.pagination` block with next/prev links.
async fn paginate(
    st: &AppState,
    site_id: i64,
    table: &str,
    path: &str,
    p: &HashMap<String, String>,
) -> Result<(Vec<i64>, Value), Response> {
    let pg = page_params(st, p)?;
    let mut ids: Vec<i64> = if let Some(b) = pg.before {
        let mut v: Vec<i64> = sqlx::query_scalar(&format!(
            "SELECT id FROM {table} WHERE site_id = $1 AND id > $2 ORDER BY id ASC LIMIT $3"
        ))
        .bind(site_id)
        .bind(b)
        .bind(pg.limit)
        .fetch_all(&st.pool)
        .await
        .map_err(internal)?;
        v.reverse();
        v
    } else {
        sqlx::query_scalar(&format!(
            "SELECT id FROM {table} WHERE site_id = $1 AND ($2::bigint IS NULL OR id < $2)
             ORDER BY id DESC LIMIT $3"
        ))
        .bind(site_id)
        .bind(pg.after)
        .bind(pg.limit)
        .fetch_all(&st.pool)
        .await
        .map_err(internal)?
    };
    ids.truncate(pg.limit as usize);
    let exists = |cond: &'static str, id: i64| {
        let pool = st.pool.clone();
        let table = table.to_string();
        async move {
            sqlx::query_scalar::<_, bool>(&format!(
                "SELECT EXISTS (SELECT 1 FROM {table} WHERE site_id = $1 AND id {cond} $2)"
            ))
            .bind(site_id)
            .bind(id)
            .fetch_one(&pool)
            .await
            .unwrap_or(false)
        }
    };
    let has_next = match ids.last() {
        Some(&l) => exists("<", l).await,
        None => false,
    };
    let has_prev = match ids.first() {
        Some(&f) => exists(">", f).await,
        None => false,
    };
    let url = |k: &str, id: i64| {
        let mut q: Vec<(String, String)> = p
            .iter()
            .filter(|(k, _)| k.as_str() != "after" && k.as_str() != "before")
            .map(|(k, v)| (k.clone(), v.clone()))
            .collect();
        q.push((k.to_string(), sign_cursor(st, id)));
        q.sort();
        let qs = url::form_urlencoded::Serializer::new(String::new())
            .extend_pairs(q)
            .finish();
        json!({ "url": format!("{}{path}?{qs}", st.web.base_url) })
    };
    let mut links = Map::new();
    if has_next {
        links.insert("next".into(), url("after", *ids.last().unwrap()));
    }
    if has_prev {
        links.insert("prev".into(), url("before", *ids.first().unwrap()));
    }
    Ok((
        ids,
        json!({ "pagination": { "has_next_page": has_next, "has_prev_page": has_prev, "links": links } }),
    ))
}

// ---------- capabilities ----------

async fn capabilities(State(st): State<AppState>, headers: HeaderMap) -> Response {
    let a = authorize(&st, &headers).await;
    // Self-hosted CE: every feature but the Sites API and SSO (Teams.Billing.allowed_features_for).
    let features: Map<String, Value> = [
        "Props",
        "SharedLinks",
        "Funnels",
        "Goals",
        "RevenueGoals",
        "SiteSegments",
        "SitesAPI",
        "StatsAPI",
        "SSO",
        "ConsolidatedView",
    ]
    .iter()
    .map(|f| {
        (
            f.to_string(),
            json!(a.is_some() && !matches!(*f, "SitesAPI" | "SSO")),
        )
    })
    .collect();
    Json(json!({
        "authorized": a.is_some(),
        "data_domain": a.as_ref().map(|a| a.domain.clone()),
        "features": features,
    }))
    .into_response()
}

// ---------- goals ----------

async fn goal_json(st: &AppState, site_id: i64, id: i64) -> Result<Option<Value>, Response> {
    let row: Option<(i64, Option<String>, Option<String>, String, Option<String>, Value)> =
        sqlx::query_as(
            "SELECT id, event_name, page_path, display_name, currency, coalesce(custom_props, '{}'::jsonb)
             FROM goals WHERE site_id = $1 AND id = $2",
        )
        .bind(site_id)
        .bind(id)
        .fetch_optional(&st.pool)
        .await
        .map_err(internal)?;
    Ok(row.map(|(id, ev, pp, display, currency, props)| match (ev, currency) {
        (None, _) => json!({"goal_type": "Goal.Pageview", "goal": {
            "id": id, "display_name": display, "path": pp, "custom_props": props}}),
        (Some(ev), None) => json!({"goal_type": "Goal.CustomEvent", "goal": {
            "id": id, "display_name": display, "event_name": ev, "custom_props": props}}),
        (Some(ev), Some(c)) => json!({"goal_type": "Goal.Revenue", "goal": {
            "id": id, "display_name": display, "event_name": ev, "currency": c, "custom_props": props}}),
    }))
}

async fn list_goals(
    State(st): State<AppState>,
    headers: HeaderMap,
    Query(p): Query<HashMap<String, String>>,
) -> Response {
    let a = auth!(st, headers);
    let (ids, meta) = match paginate(&st, a.site_id, "goals", "/api/plugins/v1/goals", &p).await {
        Ok(x) => x,
        Err(r) => return r,
    };
    let mut goals = vec![];
    for id in ids {
        match goal_json(&st, a.site_id, id).await {
            Ok(Some(g)) => goals.push(g),
            Ok(None) => {}
            Err(r) => return r,
        }
    }
    Json(json!({ "goals": goals, "meta": meta })).into_response()
}

async fn get_goal(
    State(st): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Response {
    let a = auth!(st, headers);
    let Ok(id) = id.parse::<i64>() else {
        return errors(
            StatusCode::UNPROCESSABLE_ENTITY,
            vec!["id: Invalid integer. Got: string".into()],
        );
    };
    match goal_json(&st, a.site_id, id).await {
        Ok(Some(g)) => Json(g).into_response(),
        Ok(None) => not_found(),
        Err(r) => r,
    }
}

/// `Goals.find_or_create/3`: an existing goal with the same event name (or page path) is
/// returned as is; a revenue goal must keep its currency.
async fn find_or_create_goal(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    site_id: i64,
    req: &Value,
) -> Result<i64, Vec<String>> {
    let ty = req.get("goal_type").and_then(Value::as_str).unwrap_or("");
    let g = req.get("goal").cloned().unwrap_or(json!({}));
    let mut body = json!({ "custom_props": g.get("custom_props").cloned().unwrap_or(json!({})) });
    match ty {
        "Goal.CustomEvent" | "Goal.Revenue" => {
            body["event_name"] = g.get("event_name").cloned().unwrap_or(Value::Null);
            if ty == "Goal.Revenue" {
                body["currency"] = g.get("currency").cloned().unwrap_or(Value::Null);
                if body["currency"].is_null() {
                    return Err(vec!["currency: can't be blank".into()]);
                }
            }
        }
        "Goal.Pageview" => {
            body["page_path"] = g.get("path").cloned().unwrap_or(Value::Null);
        }
        _ => return Err(vec!["goal_type: is invalid".into()]),
    }
    let b: GoalBody = serde_json::from_value(body).map_err(|e| vec![format!("goal: {e}")])?;
    let (ev, pp, display, currency, scroll, props) = validate_goal(&b).map_err(|e| match e {
        crate::web::ApiError::Validation(m) => m
            .into_iter()
            .flat_map(|(k, vs)| vs.into_iter().map(move |v| format!("{k}: {v}")))
            .collect::<Vec<_>>(),
        other => vec![format!("{other:?}")],
    })?;
    let existing: Option<(i64, Option<String>)> = sqlx::query_as(
        "SELECT id, currency FROM goals WHERE site_id = $1
           AND (($2::text IS NOT NULL AND event_name = $2)
             OR ($2::text IS NULL AND page_path = $3 AND scroll_threshold = -1))",
    )
    .bind(site_id)
    .bind(&ev)
    .bind(&pp)
    .fetch_optional(&mut **tx)
    .await
    .map_err(|e| vec![e.to_string()])?;
    if let Some((id, cur)) = existing {
        if currency.is_some() && cur != currency {
            return Err(vec![format!(
                "event_name: '{}' (with currency: {}) has already been taken",
                ev.unwrap_or_default(),
                cur.unwrap_or_default()
            )]);
        }
        return Ok(id);
    }
    sqlx::query_scalar(&format!(
        "INSERT INTO goals (site_id, event_name, page_path, display_name, currency, scroll_threshold, custom_props, inserted_at, updated_at)
         VALUES ($1, $2, $3, $4, $5, $6, $7, {NOW}, {NOW}) RETURNING id"
    ))
    .bind(site_id)
    .bind(&ev)
    .bind(&pp)
    .bind(&display)
    .bind(&currency)
    .bind(scroll)
    .bind(&props)
    .fetch_one(&mut **tx)
    .await
    .map_err(|e| {
        if unique_violation(&e) {
            vec!["display_name: has already been taken".to_string()]
        } else {
            vec![e.to_string()]
        }
    })
}

async fn create_goals(
    State(st): State<AppState>,
    headers: HeaderMap,
    Json(b): Json<Value>,
) -> Response {
    let a = auth!(st, headers);
    let reqs: Vec<Value> = match b.get("goals") {
        Some(Value::Array(gs)) => gs.clone(),
        _ if b.get("goal").is_some() => vec![b.clone()],
        _ => {
            return errors(
                StatusCode::UNPROCESSABLE_ENTITY,
                vec!["Failed to cast value to one of: no schemas validate".into()],
            )
        }
    };
    let mut tx = match st.pool.begin().await {
        Ok(t) => t,
        Err(e) => return internal(e),
    };
    let mut ids = vec![];
    for r in &reqs {
        match find_or_create_goal(&mut tx, a.site_id, r).await {
            Ok(id) => ids.push(id),
            Err(details) => return errors(StatusCode::UNPROCESSABLE_ENTITY, details),
        }
    }
    if let Err(e) = tx.commit().await {
        return internal(e);
    }
    let mut goals = vec![];
    for id in &ids {
        if let Ok(Some(g)) = goal_json(&st, a.site_id, *id).await {
            goals.push(g);
        }
    }
    let mut resp = (
        StatusCode::CREATED,
        Json(json!({ "goals": goals, "meta": { "pagination": {
            "has_next_page": false, "has_prev_page": false, "links": {} } } })),
    )
        .into_response();
    for id in ids {
        if let Ok(v) = format!("{}/api/plugins/v1/goals/{id}", st.web.base_url).parse() {
            resp.headers_mut().append(header::LOCATION, v);
        }
    }
    resp
}

async fn delete_ids(st: &AppState, site_id: i64, ids: &[i64]) -> Response {
    match sqlx::query("DELETE FROM goals WHERE site_id = $1 AND id = ANY($2)")
        .bind(site_id)
        .bind(ids)
        .execute(&st.pool)
        .await
    {
        Ok(_) => StatusCode::NO_CONTENT.into_response(),
        Err(e) => internal(e),
    }
}

async fn delete_goal(
    State(st): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Response {
    let a = auth!(st, headers);
    let Ok(id) = id.parse::<i64>() else {
        return errors(
            StatusCode::UNPROCESSABLE_ENTITY,
            vec!["id: Invalid integer. Got: string".into()],
        );
    };
    delete_ids(&st, a.site_id, &[id]).await
}

async fn delete_goals(
    State(st): State<AppState>,
    headers: HeaderMap,
    Json(b): Json<Value>,
) -> Response {
    let a = auth!(st, headers);
    let Some(ids) = b
        .get("goal_ids")
        .and_then(Value::as_array)
        .map(|a| a.iter().filter_map(Value::as_i64).collect::<Vec<_>>())
    else {
        return errors(
            StatusCode::UNPROCESSABLE_ENTITY,
            vec!["goal_ids: Missing field: goal_ids".into()],
        );
    };
    delete_ids(&st, a.site_id, &ids).await
}

// ---------- shared links ----------

async fn link_json(st: &AppState, a: &Authorized, id: i64) -> Result<Option<Value>, Response> {
    let row: Option<(i64, String, String, bool)> = sqlx::query_as(
        "SELECT id, name, slug, password_hash IS NOT NULL FROM shared_links WHERE site_id = $1 AND id = $2",
    )
    .bind(a.site_id)
    .bind(id)
    .fetch_optional(&st.pool)
    .await
    .map_err(internal)?;
    let domain: String = url::form_urlencoded::byte_serialize(a.domain.as_bytes()).collect();
    Ok(row.map(|(id, name, slug, pw)| {
        json!({ "shared_link": {
            "id": id, "name": name, "password_protected": pw,
            "href": format!("{}/share/{domain}?auth={slug}", st.web.base_url),
        }})
    }))
}

async fn list_links(
    State(st): State<AppState>,
    headers: HeaderMap,
    Query(p): Query<HashMap<String, String>>,
) -> Response {
    let a = auth!(st, headers);
    let (ids, meta) = match paginate(
        &st,
        a.site_id,
        "shared_links",
        "/api/plugins/v1/shared_links",
        &p,
    )
    .await
    {
        Ok(x) => x,
        Err(r) => return r,
    };
    let mut links = vec![];
    for id in ids {
        match link_json(&st, &a, id).await {
            Ok(Some(l)) => links.push(l),
            Ok(None) => {}
            Err(r) => return r,
        }
    }
    Json(json!({ "shared_links": links, "meta": meta })).into_response()
}

async fn get_link(
    State(st): State<AppState>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Response {
    let a = auth!(st, headers);
    let Ok(id) = id.parse::<i64>() else {
        return errors(
            StatusCode::UNPROCESSABLE_ENTITY,
            vec!["id: Invalid integer. Got: string".into()],
        );
    };
    match link_json(&st, &a, id).await {
        Ok(Some(l)) => Json(l).into_response(),
        Ok(None) => not_found(),
        Err(r) => r,
    }
}

/// `SharedLinks.get_or_create/3`.
async fn create_link(
    State(st): State<AppState>,
    headers: HeaderMap,
    Json(b): Json<Value>,
) -> Response {
    let a = auth!(st, headers);
    let Some(name) = b
        .pointer("/shared_link/name")
        .and_then(Value::as_str)
        .map(str::to_string)
        .filter(|n| !n.trim().is_empty())
    else {
        return errors(
            StatusCode::UNPROCESSABLE_ENTITY,
            vec!["shared_link: Missing field: name".into()],
        );
    };
    let existing: Option<i64> =
        match sqlx::query_scalar("SELECT id FROM shared_links WHERE site_id = $1 AND name = $2")
            .bind(a.site_id)
            .bind(&name)
            .fetch_optional(&st.pool)
            .await
        {
            Ok(x) => x,
            Err(e) => return internal(e),
        };
    let id = match existing {
        Some(id) => id,
        None => {
            let password = b
                .pointer("/shared_link/password")
                .and_then(Value::as_str)
                .filter(|p| !p.is_empty())
                .map(str::to_string);
            let hash = match password {
                Some(p) => match crypto::hash_password(p).await {
                    Ok(h) => Some(h),
                    Err(e) => return internal(e),
                },
                None => None,
            };
            match sqlx::query_scalar(&format!(
                "INSERT INTO shared_links (site_id, slug, name, password_hash, inserted_at, updated_at)
                 VALUES ($1, $2, $3, $4, {NOW}, {NOW}) RETURNING id"
            ))
            .bind(a.site_id)
            .bind(crate::teams::nanoid())
            .bind(&name)
            .bind(hash)
            .fetch_one(&st.pool)
            .await
            {
                Ok(id) => id,
                Err(e) => return internal(e),
            }
        }
    };
    match link_json(&st, &a, id).await {
        Ok(Some(l)) => {
            let mut r = (StatusCode::CREATED, Json(l)).into_response();
            if let Ok(v) = format!("{}/api/plugins/v1/shared_links/{id}", st.web.base_url).parse() {
                r.headers_mut().insert(header::LOCATION, v);
            }
            r
        }
        Ok(None) => not_found(),
        Err(r) => r,
    }
}

// ---------- custom props ----------

fn prop_keys(b: &Value) -> Option<Vec<String>> {
    match (b.get("custom_props"), b.pointer("/custom_prop/key")) {
        (Some(Value::Array(ps)), _) => ps
            .iter()
            .map(|p| {
                p.pointer("/custom_prop/key")
                    .and_then(Value::as_str)
                    .map(String::from)
            })
            .collect(),
        (_, Some(Value::String(k))) => Some(vec![k.clone()]),
        _ => None,
    }
}

async fn enable_props(
    State(st): State<AppState>,
    headers: HeaderMap,
    Json(b): Json<Value>,
) -> Response {
    let a = auth!(st, headers);
    let Some(keys) = prop_keys(&b) else {
        return errors(
            StatusCode::UNPROCESSABLE_ENTITY,
            vec!["Failed to cast value to one of: no schemas validate".into()],
        );
    };
    let keys: Vec<String> = keys.iter().map(|k| k.trim().to_string()).collect();
    if keys.iter().any(|k| k.is_empty() || k.chars().count() > 300) {
        return errors(
            StatusCode::UNPROCESSABLE_ENTITY,
            vec!["allowed_event_props: must be between 1 and 300 characters".into()],
        );
    }
    let props: Result<Option<Vec<String>>, _> = sqlx::query_scalar(
        "UPDATE sites SET allowed_event_props =
           (SELECT array_agg(x ORDER BY ord) FROM (SELECT x, min(ord) AS ord FROM unnest(coalesce(allowed_event_props, '{}') || $2::varchar[]) WITH ORDINALITY AS u(x, ord) GROUP BY x) d)
         WHERE id = $1 RETURNING allowed_event_props::text[]",
    )
    .bind(a.site_id)
    .bind(&keys)
    .fetch_one(&st.pool)
    .await;
    match props {
        Ok(p) => (
            StatusCode::CREATED,
            Json(json!({ "custom_props": p.unwrap_or_default().into_iter()
                .map(|k| json!({ "custom_prop": { "key": k } })).collect::<Vec<_>>() })),
        )
            .into_response(),
        Err(e) => internal(e),
    }
}

async fn disable_props(
    State(st): State<AppState>,
    headers: HeaderMap,
    Json(b): Json<Value>,
) -> Response {
    let a = auth!(st, headers);
    let Some(keys) = prop_keys(&b) else {
        return errors(
            StatusCode::UNPROCESSABLE_ENTITY,
            vec!["Failed to cast value to one of: no schemas validate".into()],
        );
    };
    match sqlx::query(
        "UPDATE sites SET allowed_event_props =
           (SELECT array_agg(x) FROM unnest(allowed_event_props) x WHERE NOT (x = ANY($2::varchar[])))
         WHERE id = $1",
    )
    .bind(a.site_id)
    .bind(&keys)
    .execute(&st.pool)
    .await
    {
        Ok(_) => StatusCode::NO_CONTENT.into_response(),
        Err(e) => internal(e),
    }
}

// ---------- tracker script configuration ----------

async fn tracker_json(st: &AppState, site_id: i64) -> Response {
    let ins = sqlx::query(&format!(
        "INSERT INTO tracker_script_configuration (id, site_id, inserted_at, updated_at)
         VALUES ($1, $2, {NOW}, {NOW}) ON CONFLICT (site_id) DO NOTHING"
    ))
    .bind(format!("pa-{}", crate::teams::nanoid()))
    .bind(site_id)
    .execute(&st.pool)
    .await;
    if let Err(e) = ins {
        return internal(e);
    }
    let v: Result<Value, _> = sqlx::query_scalar(
        "SELECT jsonb_build_object('tracker_script_configuration', jsonb_build_object(
           'id', id, 'installation_type', coalesce(installation_type, 'manual'),
           'hash_based_routing', hash_based_routing, 'outbound_links', outbound_links,
           'file_downloads', file_downloads, 'form_submissions', form_submissions))
         FROM tracker_script_configuration WHERE site_id = $1",
    )
    .bind(site_id)
    .fetch_one(&st.pool)
    .await;
    match v {
        Ok(v) => Json(v).into_response(),
        Err(e) => internal(e),
    }
}

async fn get_tracker(State(st): State<AppState>, headers: HeaderMap) -> Response {
    let a = auth!(st, headers);
    tracker_json(&st, a.site_id).await
}

async fn update_tracker(
    State(st): State<AppState>,
    headers: HeaderMap,
    Json(b): Json<Value>,
) -> Response {
    let a = auth!(st, headers);
    let Some(c) = b.get("tracker_script_configuration") else {
        return errors(
            StatusCode::UNPROCESSABLE_ENTITY,
            vec!["tracker_script_configuration: Missing field".into()],
        );
    };
    let install = c.get("installation_type").and_then(Value::as_str);
    if install.is_some_and(|t| !matches!(t, "manual" | "wordpress" | "gtm" | "npm")) {
        return errors(
            StatusCode::UNPROCESSABLE_ENTITY,
            vec!["installation_type: is invalid".into()],
        );
    }
    let flag = |k: &str| c.get(k).and_then(Value::as_bool);
    let r = sqlx::query(&format!(
        "INSERT INTO tracker_script_configuration (id, site_id, installation_type, hash_based_routing,
           outbound_links, file_downloads, form_submissions, inserted_at, updated_at)
         VALUES ($1, $2, $3, coalesce($4, false), coalesce($5, false), coalesce($6, false), coalesce($7, false), {NOW}, {NOW})
         ON CONFLICT (site_id) DO UPDATE SET
           installation_type = coalesce($3, tracker_script_configuration.installation_type),
           hash_based_routing = coalesce($4, tracker_script_configuration.hash_based_routing),
           outbound_links = coalesce($5, tracker_script_configuration.outbound_links),
           file_downloads = coalesce($6, tracker_script_configuration.file_downloads),
           form_submissions = coalesce($7, tracker_script_configuration.form_submissions),
           updated_at = {NOW}"
    ))
    .bind(format!("pa-{}", crate::teams::nanoid()))
    .bind(a.site_id)
    .bind(install)
    .bind(flag("hash_based_routing"))
    .bind(flag("outbound_links"))
    .bind(flag("file_downloads"))
    .bind(flag("form_submissions"))
    .execute(&st.pool)
    .await;
    if let Err(e) = r {
        return internal(e);
    }
    tracker_json(&st, a.site_id).await
}
