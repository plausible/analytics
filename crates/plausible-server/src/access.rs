//! Who may do what on a site, as CE's `Teams.Memberships.site_role/2`: a team member of the
//! site's team (any role but guest) has their team role; a guest has their guest role.

use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Response};
use pl_db::sqlx;

use crate::api::AppState;
use crate::web::{ApiError, SessionUser};

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Role {
    /// viewer, billing, or guest viewer
    Viewer,
    /// editor or guest editor
    Editor,
    Admin,
    Owner,
}

impl Role {
    pub fn from_ce(team_role: &str, guest_role: Option<&str>) -> Option<Role> {
        let r = if team_role == "guest" {
            guest_role?
        } else {
            team_role
        };
        Some(match r {
            "owner" => Role::Owner,
            "admin" => Role::Admin,
            "editor" => Role::Editor,
            "viewer" | "billing" => Role::Viewer,
            _ => return None,
        })
    }
}

#[derive(Clone, Debug)]
#[allow(dead_code)]
pub struct SiteAccess {
    pub site: pl_core::Site,
    pub team_id: Option<i64>,
    pub user_id: i64,
    pub role: Role,
    /// CE role name as stored: owner/admin/editor/viewer/billing, or the guest role.
    pub role_name: String,
    pub guest: bool,
}

/// Site lookup by domain plus the user's role on it.
pub async fn site_role(
    st: &AppState,
    user_id: i64,
    domain: &str,
) -> Result<Option<SiteAccess>, ApiError> {
    type Row = (i64, String, String, Option<i64>, String, Option<String>);
    let row: Option<Row> = sqlx::query_as(
        "SELECT s.id, s.domain, s.timezone, s.team_id, tm.role, gm.role
         FROM sites s
         JOIN team_memberships tm ON tm.team_id = s.team_id AND tm.user_id = $1
         LEFT JOIN guest_memberships gm ON gm.team_membership_id = tm.id AND gm.site_id = s.id
         WHERE (s.domain = $2 OR s.domain_changed_from = $2)
           AND (tm.role <> 'guest' OR gm.id IS NOT NULL)
         ORDER BY (s.domain = $2) DESC LIMIT 1",
    )
    .bind(user_id)
    .bind(domain)
    .fetch_optional(&st.pool)
    .await?;
    Ok(
        row.and_then(|(id, domain, timezone, team_id, team_role, guest_role)| {
            let role = Role::from_ce(&team_role, guest_role.as_deref())?;
            let guest = team_role == "guest";
            Some(SiteAccess {
                site: pl_core::Site::new(id, domain, timezone),
                team_id,
                user_id,
                role,
                role_name: if guest {
                    guest_role.unwrap_or_default()
                } else {
                    team_role
                },
                guest,
            })
        }),
    )
}

/// The check every site-scoped route uses. Unknown sites and sites the user can't see are
/// both 404 (as CE); too low a role is 403.
pub async fn require(
    st: &AppState,
    u: &SessionUser,
    domain: &str,
    min: Role,
) -> Result<SiteAccess, ApiError> {
    let a = site_role(st, u.user_id, domain)
        .await?
        .ok_or_else(ApiError::not_found)?;
    if a.role < min {
        return Err(ApiError::forbidden());
    }
    Ok(a)
}

/// Same check from raw headers, for routes outside this crate's extractors
/// (e.g. the import/export routes). Returns a ready error response on failure.
#[allow(dead_code)]
pub async fn require_site(
    st: &AppState,
    method: &axum::http::Method,
    headers: &HeaderMap,
    domain: &str,
    min: Role,
) -> Result<SiteAccess, Response> {
    let (mut parts, _) = axum::http::Request::builder()
        .method(method.clone())
        .body(())
        .unwrap()
        .into_parts();
    parts.headers = headers.clone();
    use axum::extract::FromRequestParts;
    let u = crate::web::CurrentUser::from_request_parts(&mut parts, st)
        .await
        .map_err(IntoResponse::into_response)?;
    require(st, &u.0, domain, min).await.map_err(|e| match e {
        ApiError::Status(StatusCode::NOT_FOUND, _) => ApiError::not_found().into_response(),
        e => e.into_response(),
    })
}
