//! Teams, members, invitations (team, guest, site transfer), on CE's tables and rules:
//! - roles owner/admin/editor/viewer/billing, guests per site (viewer/editor)
//! - owners/admins manage the team; admins can't touch owners or make owners
//! - invitations expire after 48 hours; ids are 21-char nanoids
//! - a user's implicit "My Personal Sites" team is created on first site (`get_or_create`)

use axum::extract::{Path, State};
use axum::http::StatusCode;
use axum::routing::{delete, get, post, put};
use axum::{Json, Router};
use pl_db::sqlx;
use serde::Deserialize;
use serde_json::{json, Value};

use crate::access::{self, Role};
use crate::accounts::{iso, valid_email};
use crate::api::AppState;
use crate::web::{ApiError, ApiResult, CurrentUser, SessionUser};

pub fn routes() -> Router<AppState> {
    Router::new()
        .route("/api/teams", get(list_teams))
        .route("/api/teams/{team}", put(update_team))
        .route("/api/teams/{team}/force-2fa/enable", post(enable_force_2fa))
        .route(
            "/api/teams/{team}/force-2fa/disable",
            post(disable_force_2fa),
        )
        .route("/api/teams/{team}/members", get(team_members))
        .route(
            "/api/teams/{team}/members/{user_id}",
            put(change_member_role).delete(remove_member),
        )
        .route("/api/teams/{team}/invitations", post(invite_to_team))
        .route(
            "/api/teams/{team}/invitations/{invitation_id}",
            delete(delete_team_invitation),
        )
        .route("/api/invitations", get(my_invitations))
        .route("/api/invitations/{invitation_id}/accept", post(accept))
        .route("/api/invitations/{invitation_id}/reject", post(reject))
        .route("/api/sites/invitations", get(my_invitations))
        .route(
            "/api/sites/invitations/{invitation_id}/accept",
            post(accept),
        )
        .route(
            "/api/sites/invitations/{invitation_id}/reject",
            post(reject),
        )
        .route(
            "/api/sites/{domain}/members/invitations",
            post(invite_guest),
        )
        .route("/api/sites/{domain}/members", get(site_members))
        .route(
            "/api/sites/{domain}/members/{user_id}",
            put(change_guest_role).delete(remove_guest),
        )
        .route("/api/sites/{domain}/invitations", post(invite_guest))
        .route(
            "/api/sites/{domain}/invitations/{invitation_id}",
            delete(delete_guest_invitation),
        )
        .route("/api/sites/{domain}/transfer", post(start_transfer))
        .route("/api/sites/{domain}/change-team", post(change_team))
}

pub const INVITE_HOURS: i32 = 48;

/// CE's Nanoid.generate(): 21 chars from A-Za-z0-9_-.
pub fn nanoid() -> String {
    const A: &[u8] = b"_-0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";
    (0..21)
        .map(|_| A[(rand::random::<u8>() & 63) as usize] as char)
        .collect()
}

fn team_role_rank(r: &str) -> Option<Role> {
    Role::from_ce(r, None)
}

// ---------- team lookups ----------

pub async fn user_teams_json(pool: &sqlx::PgPool, user_id: i64) -> Result<Value, ApiError> {
    let rows: Vec<(String, String, String, bool, bool)> = sqlx::query_as(
        "SELECT t.identifier::text, t.name, tm.role, t.setup_complete,
                coalesce((t.policy->>'force_2fa')::boolean, false)
         FROM team_memberships tm
         JOIN teams t ON t.id = tm.team_id WHERE tm.user_id = $1 AND tm.role <> 'guest' ORDER BY t.id",
    )
    .bind(user_id)
    .fetch_all(pool)
    .await?;
    Ok(json!(rows
        .into_iter()
        .map(|(identifier, name, role, setup, force_2fa)| json!({ "identifier": identifier, "name": name, "role": role, "setup_complete": setup, "force_2fa": force_2fa }))
        .collect::<Vec<_>>()))
}

/// Team id for a team identifier the user belongs to (not as guest).
pub async fn member_team_id(
    pool: &sqlx::PgPool,
    user_id: i64,
    identifier: &str,
) -> Result<Option<i64>, ApiError> {
    Ok(team_role(pool, user_id, identifier).await?.map(|t| t.0))
}

async fn team_role(
    pool: &sqlx::PgPool,
    user_id: i64,
    identifier: &str,
) -> Result<Option<(i64, String, String)>, ApiError> {
    Ok(sqlx::query_as(
        "SELECT t.id, tm.role, t.name FROM teams t JOIN team_memberships tm ON tm.team_id = t.id
         WHERE t.identifier::text = $2 AND tm.user_id = $1 AND tm.role <> 'guest'",
    )
    .bind(user_id)
    .bind(identifier)
    .fetch_optional(pool)
    .await?)
}

async fn require_team(
    st: &AppState,
    u: &SessionUser,
    ident: &str,
    manage: bool,
) -> Result<(i64, String, String), ApiError> {
    let t = team_role(&st.pool, u.user_id, ident)
        .await?
        .ok_or_else(ApiError::not_found)?;
    if manage && !matches!(t.1.as_str(), "owner" | "admin") {
        return Err(ApiError::forbidden());
    }
    Ok(t)
}

/// CE `Teams.get_or_create/1`: the user's not-yet-set-up owned team, or a new
/// "My Personal Sites" team.
pub async fn get_or_create_team(pool: &sqlx::PgPool, user_id: i64) -> Result<i64, ApiError> {
    let existing: Option<i64> = sqlx::query_scalar(
        "SELECT t.id FROM teams t JOIN team_memberships tm ON tm.team_id = t.id
         WHERE tm.user_id = $1 AND tm.role = 'owner' ORDER BY t.setup_complete, t.id LIMIT 1",
    )
    .bind(user_id)
    .fetch_optional(pool)
    .await?;
    if let Some(id) = existing {
        return Ok(id);
    }
    let mut tx = pool.begin().await?;
    let id: i64 = sqlx::query_scalar(
        "INSERT INTO teams (name, inserted_at, updated_at)
         VALUES ('My Personal Sites', now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC') RETURNING id",
    )
    .fetch_one(&mut *tx)
    .await?;
    sqlx::query(
        "INSERT INTO team_memberships (role, user_id, team_id, is_autocreated, inserted_at, updated_at)
         VALUES ('owner', $1, $2, true, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')",
    )
    .bind(user_id)
    .bind(id)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(id)
}

/// Deletes a team and its sites (site data removal is queued).
pub async fn delete_team(st: &AppState, team_id: i64) -> Result<(), ApiError> {
    let sites: Vec<i64> = sqlx::query_scalar("SELECT id FROM sites WHERE team_id = $1")
        .bind(team_id)
        .fetch_all(&st.pool)
        .await?;
    for id in sites {
        crate::sites::delete_site(st, id).await?;
    }
    sqlx::query("DELETE FROM teams WHERE id = $1")
        .bind(team_id)
        .execute(&st.pool)
        .await?;
    Ok(())
}

async fn list_teams(State(st): State<AppState>, CurrentUser(u): CurrentUser) -> ApiResult {
    Ok(Json(user_teams_json(&st.pool, u.user_id).await?))
}

#[derive(Deserialize)]
struct TeamUpdate {
    name: String,
}

/// Naming a team completes its setup (CE `Teams.complete_setup`).
async fn update_team(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(team): Path<String>,
    Json(b): Json<TeamUpdate>,
) -> ApiResult {
    let (team_id, _, _) = require_team(&st, &u, &team, true).await?;
    let name = b.name.trim();
    if name.is_empty() || name.len() > 255 {
        return Err(ApiError::field("name", "can't be blank"));
    }
    sqlx::query(
        "UPDATE teams SET name = $2, setup_complete = true, setup_at = COALESCE(setup_at, now() AT TIME ZONE 'UTC'),
           updated_at = now() AT TIME ZONE 'UTC' WHERE id = $1",
    )
    .bind(team_id)
    .bind(name)
    .execute(&st.pool)
    .await?;
    sqlx::query("UPDATE team_memberships SET is_autocreated = false WHERE team_id = $1")
        .bind(team_id)
        .execute(&st.pool)
        .await?;
    Ok(Json(user_teams_json(&st.pool, u.user_id).await?))
}

async fn team_members(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(team): Path<String>,
) -> ApiResult {
    let (team_id, _, _) = require_team(&st, &u, &team, false).await?;
    let members: Vec<(
        i64,
        String,
        Option<String>,
        String,
        sqlx::types::time::PrimitiveDateTime,
    )> = sqlx::query_as(
        "SELECT u.id, u.email::text, u.name, tm.role, tm.inserted_at FROM team_memberships tm
         JOIN users u ON u.id = tm.user_id WHERE tm.team_id = $1 ORDER BY tm.id",
    )
    .bind(team_id)
    .fetch_all(&st.pool)
    .await?;
    let invitations: Vec<(
        String,
        Option<String>,
        String,
        sqlx::types::time::PrimitiveDateTime,
    )> = sqlx::query_as(
        "SELECT invitation_id, email::text, role, inserted_at FROM team_invitations
         WHERE team_id = $1 AND role <> 'guest'
           AND inserted_at > now() AT TIME ZONE 'UTC' - make_interval(hours => $2) ORDER BY id",
    )
    .bind(team_id)
    .bind(INVITE_HOURS)
    .fetch_all(&st.pool)
    .await?;
    Ok(Json(json!({
        "members": members.into_iter().map(|(id, email, name, role, at)| json!({"user_id": id, "email": email, "name": name, "role": role, "inserted_at": iso(at)})).collect::<Vec<_>>(),
        "invitations": invitations.into_iter().map(|(id, email, role, at)| json!({"invitation_id": id, "email": email, "role": role, "inserted_at": iso(at)})).collect::<Vec<_>>(),
    })))
}

#[derive(Deserialize)]
struct RoleBody {
    role: String,
}

fn can_assign(actor: &str, new_role: &str) -> bool {
    match actor {
        "owner" => matches!(
            new_role,
            "owner" | "admin" | "editor" | "viewer" | "billing"
        ),
        "admin" => matches!(new_role, "admin" | "editor" | "viewer" | "billing"),
        _ => false,
    }
}

fn can_modify_member(actor: &str, current: &str) -> bool {
    match actor {
        "owner" => true,
        "admin" => matches!(current, "admin" | "editor" | "viewer"),
        _ => false,
    }
}

async fn owner_count(pool: &sqlx::PgPool, team_id: i64) -> Result<i64, ApiError> {
    Ok(sqlx::query_scalar(
        "SELECT count(*) FROM team_memberships WHERE team_id = $1 AND role = 'owner'",
    )
    .bind(team_id)
    .fetch_one(pool)
    .await?)
}

async fn change_member_role(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((team, user_id)): Path<(String, i64)>,
    Json(b): Json<RoleBody>,
) -> ApiResult {
    let (team_id, actor_role, _) = require_team(&st, &u, &team, true).await?;
    let current: String = sqlx::query_scalar(
        "SELECT role FROM team_memberships WHERE team_id = $1 AND user_id = $2 AND role <> 'guest'",
    )
    .bind(team_id)
    .bind(user_id)
    .fetch_optional(&st.pool)
    .await?
    .ok_or_else(ApiError::not_found)?;
    if !can_modify_member(&actor_role, &current) || !can_assign(&actor_role, &b.role) {
        return Err(ApiError::forbidden());
    }
    if current == "owner" && b.role != "owner" && owner_count(&st.pool, team_id).await? <= 1 {
        return Err(ApiError::new(
            StatusCode::CONFLICT,
            "The team must have at least one owner",
        ));
    }
    sqlx::query("UPDATE team_memberships SET role = $3, updated_at = now() AT TIME ZONE 'UTC' WHERE team_id = $1 AND user_id = $2")
        .bind(team_id)
        .bind(user_id)
        .bind(&b.role)
        .execute(&st.pool)
        .await?;
    Ok(Json(json!({ "ok": true })))
}

/// Removes a member, or leaves the team when `user_id` is yourself.
async fn remove_member(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((team, user_id)): Path<(String, i64)>,
) -> ApiResult {
    let leaving = user_id == u.user_id;
    let (team_id, actor_role, team_name) = require_team(&st, &u, &team, !leaving).await?;
    let (current, email, name): (String, String, Option<String>) = sqlx::query_as(
        "SELECT tm.role, u.email::text, u.name FROM team_memberships tm JOIN users u ON u.id = tm.user_id
         WHERE tm.team_id = $1 AND tm.user_id = $2",
    )
    .bind(team_id)
    .bind(user_id)
    .fetch_optional(&st.pool)
    .await?
    .ok_or_else(ApiError::not_found)?;
    if !leaving && !can_modify_member(&actor_role, &current) {
        return Err(ApiError::forbidden());
    }
    if current == "owner" && owner_count(&st.pool, team_id).await? <= 1 {
        return Err(ApiError::new(
            StatusCode::CONFLICT,
            "The team must have at least one owner",
        ));
    }
    sqlx::query("DELETE FROM team_memberships WHERE team_id = $1 AND user_id = $2")
        .bind(team_id)
        .bind(user_id)
        .execute(&st.pool)
        .await?;
    let c = st.web.mail_ctx();
    let mail = if leaving {
        pl_mail::templates::team_member_left(&c, &email, name.as_deref(), &team_name)
    } else {
        pl_mail::templates::team_member_removed(&c, &email, name.as_deref(), &team_name)
    };
    let _ = pl_mail::enqueue(&st.pool, &mail).await;
    Ok(Json(json!({ "ok": true })))
}

#[derive(Deserialize)]
struct InviteBody {
    email: String,
    role: String,
}

async fn user_by_email(pool: &sqlx::PgPool, email: &str) -> Result<Option<i64>, ApiError> {
    Ok(sqlx::query_scalar("SELECT id FROM users WHERE email = $1")
        .bind(email)
        .fetch_optional(pool)
        .await?)
}

async fn invite_to_team(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(team): Path<String>,
    Json(b): Json<InviteBody>,
) -> ApiResult {
    let (team_id, actor_role, team_name) = require_team(&st, &u, &team, true).await?;
    let email = b.email.trim().to_string();
    if !valid_email(&email) {
        return Err(ApiError::field("email", "has invalid format"));
    }
    if !can_assign(&actor_role, &b.role) {
        return Err(ApiError::forbidden());
    }
    let member: Option<String> = sqlx::query_scalar(
        "SELECT tm.role FROM team_memberships tm JOIN users u ON u.id = tm.user_id WHERE tm.team_id = $1 AND u.email = $2",
    )
    .bind(team_id)
    .bind(&email)
    .fetch_optional(&st.pool)
    .await?;
    if member.as_deref().is_some_and(|r| r != "guest") {
        return Err(ApiError::field("email", "is already a member of this team"));
    }
    // Inviting a guest to the team replaces their guest invitation (CE).
    let invitation_id = nanoid();
    sqlx::query("DELETE FROM team_invitations WHERE team_id = $1 AND email = $2")
        .bind(team_id)
        .bind(&email)
        .execute(&st.pool)
        .await?;
    sqlx::query(
        "INSERT INTO team_invitations (invitation_id, email, role, inviter_id, team_id, inserted_at, updated_at)
         VALUES ($1, $2, $3, $4, $5, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')",
    )
    .bind(&invitation_id)
    .bind(&email)
    .bind(&b.role)
    .bind(u.user_id)
    .bind(team_id)
    .execute(&st.pool)
    .await?;
    let c = st.web.mail_ctx();
    let mail = if user_by_email(&st.pool, &email).await?.is_some() {
        pl_mail::templates::existing_user_team_invitation(&c, &email, &team_name, &u.email)
    } else {
        pl_mail::templates::new_user_team_invitation(
            &c,
            &email,
            &invitation_id,
            &team_name,
            &u.email,
        )
    };
    pl_mail::enqueue(&st.pool, &mail).await?;
    Ok(Json(
        json!({ "invitation_id": invitation_id, "email": email, "role": b.role }),
    ))
}

async fn delete_team_invitation(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((team, invitation_id)): Path<(String, String)>,
) -> ApiResult {
    let (team_id, actor_role, _) = require_team(&st, &u, &team, true).await?;
    let role: String = sqlx::query_scalar(
        "SELECT role FROM team_invitations WHERE team_id = $1 AND invitation_id = $2",
    )
    .bind(team_id)
    .bind(&invitation_id)
    .fetch_optional(&st.pool)
    .await?
    .ok_or_else(ApiError::not_found)?;
    if actor_role == "admin" && role == "owner" {
        return Err(ApiError::forbidden());
    }
    sqlx::query("DELETE FROM team_invitations WHERE team_id = $1 AND invitation_id = $2")
        .bind(team_id)
        .bind(&invitation_id)
        .execute(&st.pool)
        .await?;
    Ok(Json(json!({ "ok": true })))
}

// ---------- invitations (any kind) ----------

#[derive(Clone, Debug)]
pub enum InvitationKind {
    Team {
        team_invitation_id: i64,
        role: String,
    },
    Guest {
        guest_invitation_id: i64,
        team_invitation_id: i64,
        site_id: i64,
        domain: String,
        role: String,
    },
    Transfer {
        transfer_id: i64,
        site_id: i64,
        domain: String,
        transfer_guests: bool,
    },
}

#[derive(Clone, Debug)]
#[allow(dead_code)]
pub struct Invitation {
    pub invitation_id: String,
    pub email: String,
    pub team_id: i64,
    pub team_name: String,
    pub team_identifier: String,
    pub inviter_id: i64,
    pub inviter_email: String,
    pub kind: InvitationKind,
}

impl Invitation {
    fn json(&self) -> Value {
        let (kind, role, site) = match &self.kind {
            InvitationKind::Team { role, .. } => ("team", Some(role.as_str()), None),
            InvitationKind::Guest { role, domain, .. } => {
                ("guest", Some(role.as_str()), Some(domain.as_str()))
            }
            InvitationKind::Transfer { domain, .. } => ("transfer", None, Some(domain.as_str())),
        };
        json!({
            "invitation_id": self.invitation_id, "type": kind, "role": role, "site": site,
            "team": { "name": self.team_name, "identifier": self.team_identifier },
            "inviter": self.inviter_email, "email": self.email,
        })
    }
}

/// Finds a live (under 48 h) team, guest or transfer invitation by its public id.
pub async fn find_invitation(
    pool: &sqlx::PgPool,
    id: &str,
) -> Result<Option<Invitation>, ApiError> {
    type Row = (
        String,
        String,
        i64,
        String,
        String,
        i64,
        String,
        String,
        i64,
        Option<i64>,
        Option<i64>,
        Option<String>,
        Option<String>,
        Option<bool>,
    );
    let row: Option<Row> = sqlx::query_as(
        "SELECT * FROM (
           SELECT ti.invitation_id, ti.email::text, ti.team_id, t.name, t.identifier::text, ti.inviter_id,
                  iu.email::text, 'team' AS kind, ti.id, NULL::bigint, NULL::bigint, ti.role, NULL::text, NULL::bool
           FROM team_invitations ti JOIN teams t ON t.id = ti.team_id JOIN users iu ON iu.id = ti.inviter_id
           WHERE ti.invitation_id = $1 AND ti.role <> 'guest'
             AND ti.inserted_at > now() AT TIME ZONE 'UTC' - make_interval(hours => $2)
           UNION ALL
           SELECT gi.invitation_id, ti.email::text, ti.team_id, t.name, t.identifier::text, ti.inviter_id,
                  iu.email::text, 'guest', ti.id, gi.id, gi.site_id, gi.role, s.domain, NULL
           FROM guest_invitations gi JOIN team_invitations ti ON ti.id = gi.team_invitation_id
           JOIN teams t ON t.id = ti.team_id JOIN users iu ON iu.id = ti.inviter_id JOIN sites s ON s.id = gi.site_id
           WHERE gi.invitation_id = $1 AND gi.inserted_at > now() AT TIME ZONE 'UTC' - make_interval(hours => $2)
           UNION ALL
           SELECT tr.transfer_id, tr.email::text, s.team_id, t.name, t.identifier::text, tr.initiator_id,
                  iu.email::text, 'transfer', tr.id, NULL, tr.site_id, NULL, s.domain, tr.transfer_guests
           FROM team_site_transfers tr JOIN sites s ON s.id = tr.site_id JOIN teams t ON t.id = s.team_id
           JOIN users iu ON iu.id = tr.initiator_id
           WHERE tr.transfer_id = $1 AND tr.inserted_at > now() AT TIME ZONE 'UTC' - make_interval(hours => $2)
         ) x LIMIT 1",
    )
    .bind(id)
    .bind(INVITE_HOURS)
    .fetch_optional(pool)
    .await?;
    Ok(row.map(
        |(
            invitation_id,
            email,
            team_id,
            team_name,
            team_identifier,
            inviter_id,
            inviter_email,
            kind,
            a,
            b,
            site_id,
            role,
            domain,
            tg,
        )| {
            let kind = match kind.as_str() {
                "team" => InvitationKind::Team {
                    team_invitation_id: a,
                    role: role.unwrap_or_default(),
                },
                "guest" => InvitationKind::Guest {
                    guest_invitation_id: b.unwrap_or_default(),
                    team_invitation_id: a,
                    site_id: site_id.unwrap_or_default(),
                    domain: domain.unwrap_or_default(),
                    role: role.unwrap_or_default(),
                },
                _ => InvitationKind::Transfer {
                    transfer_id: a,
                    site_id: site_id.unwrap_or_default(),
                    domain: domain.unwrap_or_default(),
                    transfer_guests: tg.unwrap_or(true),
                },
            };
            Invitation {
                invitation_id,
                email,
                team_id,
                team_name,
                team_identifier,
                inviter_id,
                inviter_email,
                kind,
            }
        },
    ))
}

async fn my_invitations(State(st): State<AppState>, CurrentUser(u): CurrentUser) -> ApiResult {
    let ids: Vec<String> = sqlx::query_scalar(
        "SELECT invitation_id FROM team_invitations WHERE email = $1 AND role <> 'guest'
         UNION ALL SELECT gi.invitation_id FROM guest_invitations gi JOIN team_invitations ti ON ti.id = gi.team_invitation_id WHERE ti.email = $1
         UNION ALL SELECT transfer_id FROM team_site_transfers WHERE email = $1",
    )
    .bind(&u.email)
    .fetch_all(&st.pool)
    .await?;
    let mut out = vec![];
    for id in ids {
        if let Some(inv) = find_invitation(&st.pool, &id).await? {
            out.push(inv.json());
        }
    }
    Ok(Json(json!(out)))
}

async fn invitation_for(st: &AppState, u: &SessionUser, id: &str) -> Result<Invitation, ApiError> {
    let inv = find_invitation(&st.pool, id).await?.ok_or_else(|| {
        ApiError::new(
            StatusCode::NOT_FOUND,
            "Invitation has expired or was removed",
        )
    })?;
    if !inv.email.eq_ignore_ascii_case(&u.email) {
        return Err(ApiError::new(
            StatusCode::NOT_FOUND,
            "Invitation has expired or was removed",
        ));
    }
    Ok(inv)
}

#[derive(Deserialize, Default)]
struct AcceptBody {
    /// For site transfers: destination team identifier (default: your own team).
    team: Option<String>,
}

async fn accept(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(id): Path<String>,
    body: Option<Json<AcceptBody>>,
) -> ApiResult {
    let inv = invitation_for(&st, &u, &id).await?;
    if let InvitationKind::Transfer { .. } = inv.kind {
        let dest = match body.and_then(|b| b.0.team) {
            Some(ident) => {
                let (tid, role, _) = require_team(&st, &u, &ident, false).await?;
                if role != "owner" && role != "admin" {
                    return Err(ApiError::forbidden());
                }
                tid
            }
            None => get_or_create_team(&st.pool, u.user_id).await?,
        };
        accept_transfer(&st, &inv, u.user_id, dest).await?;
    } else {
        accept_invitation(&st, &inv, u.user_id).await?;
    }
    Ok(Json(json!({ "ok": true })))
}

/// Accepts a team or guest invitation (also used right after registering from an invite link).
pub async fn accept_invitation(
    st: &AppState,
    inv: &Invitation,
    user_id: i64,
) -> Result<(), ApiError> {
    let mut tx = st.pool.begin().await?;
    match &inv.kind {
        InvitationKind::Team {
            team_invitation_id,
            role,
        } => {
            // An existing guest is promoted: their guest memberships go away.
            sqlx::query(
                "INSERT INTO team_memberships (role, user_id, team_id, inserted_at, updated_at)
                 VALUES ($1, $2, $3, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')
                 ON CONFLICT (team_id, user_id) DO UPDATE SET role = EXCLUDED.role, updated_at = EXCLUDED.updated_at",
            )
            .bind(role)
            .bind(user_id)
            .bind(inv.team_id)
            .execute(&mut *tx)
            .await?;
            sqlx::query(
                "DELETE FROM guest_memberships WHERE team_membership_id =
                   (SELECT id FROM team_memberships WHERE team_id = $1 AND user_id = $2)",
            )
            .bind(inv.team_id)
            .bind(user_id)
            .execute(&mut *tx)
            .await?;
            sqlx::query("DELETE FROM team_invitations WHERE id = $1")
                .bind(team_invitation_id)
                .execute(&mut *tx)
                .await?;
        }
        InvitationKind::Guest {
            guest_invitation_id,
            team_invitation_id,
            site_id,
            role,
            ..
        } => {
            let tm_id: i64 = sqlx::query_scalar(
                "INSERT INTO team_memberships (role, user_id, team_id, inserted_at, updated_at)
                 VALUES ('guest', $1, $2, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')
                 ON CONFLICT (team_id, user_id) DO UPDATE SET updated_at = team_memberships.updated_at
                 RETURNING id",
            )
            .bind(user_id)
            .bind(inv.team_id)
            .fetch_one(&mut *tx)
            .await?;
            let is_guest: bool =
                sqlx::query_scalar("SELECT role = 'guest' FROM team_memberships WHERE id = $1")
                    .bind(tm_id)
                    .fetch_one(&mut *tx)
                    .await?;
            if is_guest {
                sqlx::query(
                    "INSERT INTO guest_memberships (role, team_membership_id, site_id, inserted_at, updated_at)
                     SELECT $1, $2, $3, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC'
                     WHERE NOT EXISTS (SELECT 1 FROM guest_memberships WHERE team_membership_id = $2 AND site_id = $3)",
                )
                .bind(role)
                .bind(tm_id)
                .bind(site_id)
                .execute(&mut *tx)
                .await?;
            }
            sqlx::query("DELETE FROM guest_invitations WHERE id = $1")
                .bind(guest_invitation_id)
                .execute(&mut *tx)
                .await?;
            sqlx::query(
                "DELETE FROM team_invitations ti WHERE ti.id = $1
                 AND NOT EXISTS (SELECT 1 FROM guest_invitations gi WHERE gi.team_invitation_id = ti.id)",
            )
            .bind(team_invitation_id)
            .execute(&mut *tx)
            .await?;
        }
        InvitationKind::Transfer { .. } => {
            return Err(ApiError::new(
                StatusCode::BAD_REQUEST,
                "Use accept with a team",
            ))
        }
    }
    tx.commit().await?;
    let email: String = sqlx::query_scalar("SELECT email::text FROM users WHERE id = $1")
        .bind(user_id)
        .fetch_one(&st.pool)
        .await?;
    let c = st.web.mail_ctx();
    let mail = match &inv.kind {
        InvitationKind::Guest { domain, .. } => pl_mail::templates::guest_invitation_accepted(
            &c,
            &inv.inviter_email,
            &email,
            domain,
            &inv.team_identifier,
        ),
        _ => pl_mail::templates::team_invitation_accepted(
            &c,
            &inv.inviter_email,
            &email,
            &inv.team_name,
            &inv.team_identifier,
        ),
    };
    let _ = pl_mail::enqueue(&st.pool, &mail).await;
    Ok(())
}

async fn accept_transfer(
    st: &AppState,
    inv: &Invitation,
    user_id: i64,
    dest_team: i64,
) -> Result<(), ApiError> {
    let InvitationKind::Transfer {
        transfer_id,
        site_id,
        transfer_guests,
        ..
    } = inv.kind
    else {
        return Err(ApiError::not_found());
    };
    move_site(st, site_id, dest_team, transfer_guests).await?;
    sqlx::query("DELETE FROM team_site_transfers WHERE id = $1")
        .bind(transfer_id)
        .execute(&st.pool)
        .await?;
    let _ = user_id;
    Ok(())
}

/// Moves a site to another team. Guests come along as guests of the new team when asked.
pub async fn move_site(
    st: &AppState,
    site_id: i64,
    dest_team: i64,
    transfer_guests: bool,
) -> Result<(), ApiError> {
    let mut tx = st.pool.begin().await?;
    let guests: Vec<(i64, String)> = sqlx::query_as(
        "SELECT tm.user_id, gm.role FROM guest_memberships gm JOIN team_memberships tm ON tm.id = gm.team_membership_id
         WHERE gm.site_id = $1",
    )
    .bind(site_id)
    .fetch_all(&mut *tx)
    .await?;
    sqlx::query("DELETE FROM guest_memberships WHERE site_id = $1")
        .bind(site_id)
        .execute(&mut *tx)
        .await?;
    sqlx::query("DELETE FROM guest_invitations WHERE site_id = $1")
        .bind(site_id)
        .execute(&mut *tx)
        .await?;
    sqlx::query(
        "UPDATE sites SET team_id = $2, updated_at = now() AT TIME ZONE 'UTC' WHERE id = $1",
    )
    .bind(site_id)
    .bind(dest_team)
    .execute(&mut *tx)
    .await?;
    if transfer_guests {
        for (uid, role) in guests {
            let tm_id: i64 = sqlx::query_scalar(
                "INSERT INTO team_memberships (role, user_id, team_id, inserted_at, updated_at)
                 VALUES ('guest', $1, $2, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')
                 ON CONFLICT (team_id, user_id) DO UPDATE SET updated_at = team_memberships.updated_at RETURNING id",
            )
            .bind(uid)
            .bind(dest_team)
            .fetch_one(&mut *tx)
            .await?;
            sqlx::query(
                "INSERT INTO guest_memberships (role, team_membership_id, site_id, inserted_at, updated_at)
                 SELECT $1, $2, $3, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC'
                 FROM team_memberships WHERE id = $2 AND role = 'guest'",
            )
            .bind(role)
            .bind(tm_id)
            .bind(site_id)
            .execute(&mut *tx)
            .await?;
        }
    }
    // Guest team memberships left without any site are cleaned up.
    sqlx::query(
        "DELETE FROM team_memberships tm WHERE tm.role = 'guest'
         AND NOT EXISTS (SELECT 1 FROM guest_memberships gm WHERE gm.team_membership_id = tm.id)",
    )
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    Ok(())
}

async fn reject(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(id): Path<String>,
) -> ApiResult {
    let inv = invitation_for(&st, &u, &id).await?;
    let c = st.web.mail_ctx();
    match &inv.kind {
        InvitationKind::Team {
            team_invitation_id, ..
        } => {
            sqlx::query("DELETE FROM team_invitations WHERE id = $1")
                .bind(team_invitation_id)
                .execute(&st.pool)
                .await?;
            let _ = pl_mail::enqueue(
                &st.pool,
                &pl_mail::templates::team_invitation_rejected(
                    &c,
                    &inv.inviter_email,
                    &u.email,
                    &inv.team_name,
                    &inv.team_identifier,
                ),
            )
            .await;
        }
        InvitationKind::Guest {
            guest_invitation_id,
            team_invitation_id,
            domain,
            ..
        } => {
            sqlx::query("DELETE FROM guest_invitations WHERE id = $1")
                .bind(guest_invitation_id)
                .execute(&st.pool)
                .await?;
            sqlx::query("DELETE FROM team_invitations ti WHERE id = $1 AND NOT EXISTS (SELECT 1 FROM guest_invitations gi WHERE gi.team_invitation_id = ti.id)")
                .bind(team_invitation_id)
                .execute(&st.pool)
                .await?;
            let _ = pl_mail::enqueue(
                &st.pool,
                &pl_mail::templates::guest_invitation_rejected(
                    &c,
                    &inv.inviter_email,
                    &u.email,
                    domain,
                    &inv.team_identifier,
                ),
            )
            .await;
        }
        InvitationKind::Transfer { transfer_id, .. } => {
            sqlx::query("DELETE FROM team_site_transfers WHERE id = $1")
                .bind(transfer_id)
                .execute(&st.pool)
                .await?;
        }
    }
    Ok(Json(json!({ "ok": true })))
}

// ---------- site members (guests) ----------

async fn site_members(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    let rows: Vec<(i64, String, Option<String>, String, Option<String>)> = sqlx::query_as(
        "SELECT u.id, u.email::text, u.name, tm.role, gm.role FROM team_memberships tm
         JOIN users u ON u.id = tm.user_id
         LEFT JOIN guest_memberships gm ON gm.team_membership_id = tm.id AND gm.site_id = $2
         WHERE tm.team_id = $1 AND (tm.role <> 'guest' OR gm.id IS NOT NULL) ORDER BY tm.id",
    )
    .bind(a.team_id)
    .bind(a.site.id)
    .fetch_all(&st.pool)
    .await?;
    let invites: Vec<(String, Option<String>, String)> = sqlx::query_as(
        "SELECT gi.invitation_id, ti.email::text, gi.role FROM guest_invitations gi
         JOIN team_invitations ti ON ti.id = gi.team_invitation_id
         WHERE gi.site_id = $1 AND gi.inserted_at > now() AT TIME ZONE 'UTC' - make_interval(hours => $2)",
    )
    .bind(a.site.id)
    .bind(INVITE_HOURS)
    .fetch_all(&st.pool)
    .await?;
    Ok(Json(json!({
        "members": rows.into_iter().map(|(id, email, name, tr, gr)| {
            let guest = tr == "guest";
            json!({"user_id": id, "email": email, "name": name, "role": if guest { gr } else { Some(tr) }, "guest": guest})
        }).collect::<Vec<_>>(),
        "invitations": invites.into_iter().map(|(id, email, role)| json!({"invitation_id": id, "email": email, "role": role})).collect::<Vec<_>>(),
    })))
}

async fn invite_guest(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<InviteBody>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Admin).await?;
    let team_id = a.team_id.ok_or_else(ApiError::not_found)?;
    let email = b.email.trim().to_string();
    if !valid_email(&email) {
        return Err(ApiError::field("email", "has invalid format"));
    }
    if !matches!(b.role.as_str(), "viewer" | "editor") {
        return Err(ApiError::field("role", "is invalid"));
    }
    if access::site_role(
        &st,
        user_by_email(&st.pool, &email).await?.unwrap_or(-1),
        &domain,
    )
    .await?
    .is_some()
    {
        return Err(ApiError::field("email", "is already a member of this site"));
    }
    let ti_id: i64 = match sqlx::query_scalar::<_, i64>("SELECT id FROM team_invitations WHERE team_id = $1 AND email = $2")
        .bind(team_id)
        .bind(&email)
        .fetch_optional(&st.pool)
        .await?
    {
        Some(id) => id,
        None => sqlx::query_scalar(
            "INSERT INTO team_invitations (invitation_id, email, role, inviter_id, team_id, inserted_at, updated_at)
             VALUES ($1, $2, 'guest', $3, $4, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC') RETURNING id",
        )
        .bind(nanoid())
        .bind(&email)
        .bind(u.user_id)
        .bind(team_id)
        .fetch_one(&st.pool)
        .await?,
    };
    let invitation_id = nanoid();
    sqlx::query("DELETE FROM guest_invitations WHERE team_invitation_id = $1 AND site_id = $2")
        .bind(ti_id)
        .bind(a.site.id)
        .execute(&st.pool)
        .await?;
    sqlx::query(
        "INSERT INTO guest_invitations (invitation_id, role, site_id, team_invitation_id, inserted_at, updated_at)
         VALUES ($1, $2, $3, $4, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')",
    )
    .bind(&invitation_id)
    .bind(&b.role)
    .bind(a.site.id)
    .bind(ti_id)
    .execute(&st.pool)
    .await?;
    let c = st.web.mail_ctx();
    let mail = if user_by_email(&st.pool, &email).await?.is_some() {
        pl_mail::templates::existing_user_invitation(&c, &email, &a.site.domain, &u.email)
    } else {
        pl_mail::templates::new_user_invitation(
            &c,
            &email,
            &invitation_id,
            &a.site.domain,
            &u.email,
        )
    };
    pl_mail::enqueue(&st.pool, &mail).await?;
    Ok(Json(
        json!({ "invitation_id": invitation_id, "email": email, "role": b.role }),
    ))
}

async fn change_guest_role(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, user_id)): Path<(String, i64)>,
    Json(b): Json<RoleBody>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Admin).await?;
    if !matches!(b.role.as_str(), "viewer" | "editor") {
        return Err(ApiError::field("role", "is invalid"));
    }
    let n = sqlx::query(
        "UPDATE guest_memberships gm SET role = $3, updated_at = now() AT TIME ZONE 'UTC'
         FROM team_memberships tm WHERE tm.id = gm.team_membership_id AND gm.site_id = $1 AND tm.user_id = $2",
    )
    .bind(a.site.id)
    .bind(user_id)
    .bind(&b.role)
    .execute(&st.pool)
    .await?
    .rows_affected();
    if n == 0 {
        return Err(ApiError::not_found());
    }
    Ok(Json(json!({ "ok": true })))
}

async fn remove_guest(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, user_id)): Path<(String, i64)>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Viewer).await?;
    if user_id != u.user_id && a.role < Role::Admin {
        return Err(ApiError::forbidden());
    }
    let row: Option<(String, Option<String>)> = sqlx::query_as(
        "DELETE FROM guest_memberships gm USING team_memberships tm, users u
         WHERE tm.id = gm.team_membership_id AND u.id = tm.user_id AND gm.site_id = $1 AND tm.user_id = $2
         RETURNING u.email::text, u.name",
    )
    .bind(a.site.id)
    .bind(user_id)
    .fetch_optional(&st.pool)
    .await?;
    let (email, name) = row.ok_or_else(ApiError::not_found)?;
    sqlx::query(
        "DELETE FROM team_memberships tm WHERE tm.user_id = $1 AND tm.role = 'guest'
         AND NOT EXISTS (SELECT 1 FROM guest_memberships gm WHERE gm.team_membership_id = tm.id)",
    )
    .bind(user_id)
    .execute(&st.pool)
    .await?;
    if user_id != u.user_id {
        let _ = pl_mail::enqueue(
            &st.pool,
            &pl_mail::templates::site_member_removed(
                &st.web.mail_ctx(),
                &email,
                name.as_deref(),
                &a.site.domain,
            ),
        )
        .await;
    }
    Ok(Json(json!({ "ok": true })))
}

async fn delete_guest_invitation(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path((domain, id)): Path<(String, String)>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Admin).await?;
    let ti: Option<i64> = sqlx::query_scalar("DELETE FROM guest_invitations WHERE site_id = $1 AND invitation_id = $2 RETURNING team_invitation_id")
        .bind(a.site.id)
        .bind(&id)
        .fetch_optional(&st.pool)
        .await?;
    let ti = ti.ok_or_else(ApiError::not_found)?;
    sqlx::query("DELETE FROM team_invitations ti WHERE id = $1 AND NOT EXISTS (SELECT 1 FROM guest_invitations gi WHERE gi.team_invitation_id = ti.id)")
        .bind(ti)
        .execute(&st.pool)
        .await?;
    Ok(Json(json!({ "ok": true })))
}

// ---------- ownership transfer ----------

#[derive(Deserialize)]
struct TransferBody {
    email: String,
}

/// CE "Transfer ownership": emails a 48 h request; the recipient picks a team on accept.
async fn start_transfer(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<TransferBody>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Admin).await?;
    let email = b.email.trim().to_string();
    if !valid_email(&email) {
        return Err(ApiError::field("email", "has invalid format"));
    }
    let transfer_id = nanoid();
    sqlx::query("DELETE FROM team_site_transfers WHERE site_id = $1 AND email = $2")
        .bind(a.site.id)
        .bind(&email)
        .execute(&st.pool)
        .await?;
    sqlx::query(
        "INSERT INTO team_site_transfers (transfer_id, email, transfer_guests, site_id, initiator_id, inserted_at, updated_at)
         VALUES ($1, $2, true, $3, $4, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')",
    )
    .bind(&transfer_id)
    .bind(&email)
    .bind(a.site.id)
    .bind(u.user_id)
    .execute(&st.pool)
    .await?;
    let has_account = user_by_email(&st.pool, &email).await?.is_some();
    let mail = pl_mail::templates::ownership_transfer_request(
        &st.web.mail_ctx(),
        &email,
        &transfer_id,
        &a.site.domain,
        &u.email,
        has_account,
    );
    pl_mail::enqueue(&st.pool, &mail).await?;
    Ok(Json(json!({ "transfer_id": transfer_id, "email": email })))
}

#[derive(Deserialize)]
struct ChangeTeamBody {
    team: String,
}

/// CE "Change team": move a site between two teams you own or administer.
async fn change_team(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(domain): Path<String>,
    Json(b): Json<ChangeTeamBody>,
) -> ApiResult {
    let a = access::require(&st, &u, &domain, Role::Admin).await?;
    if a.guest {
        return Err(ApiError::forbidden());
    }
    let (dest, role, _) = require_team(&st, &u, &b.team, true).await?;
    if team_role_rank(&role) < Some(Role::Admin) {
        return Err(ApiError::forbidden());
    }
    if Some(dest) == a.team_id {
        return Ok(Json(json!({ "ok": true })));
    }
    move_site(&st, a.site.id, dest, true).await?;
    Ok(Json(json!({ "ok": true })))
}

// ---------- force 2FA (Teams.enable_force_2fa / disable_force_2fa) ----------

async fn set_force_2fa(st: &AppState, team_id: i64, on: bool) -> Result<(), ApiError> {
    sqlx::query(
        "UPDATE teams SET policy = coalesce(policy, '{}'::jsonb) || jsonb_build_object('force_2fa', $2::boolean),
           updated_at = now() AT TIME ZONE 'UTC' WHERE id = $1",
    )
    .bind(team_id)
    .bind(on)
    .execute(&st.pool)
    .await?;
    Ok(())
}

async fn enable_force_2fa(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(team): Path<String>,
) -> ApiResult {
    let (team_id, _, _) = require_team(&st, &u, &team, true).await?;
    set_force_2fa(&st, team_id, true).await?;
    // Members (not guests) other than the enabling user who have no 2FA yet get an email.
    let (team_name, ident): (String, String) =
        sqlx::query_as("SELECT name, identifier::text FROM teams WHERE id = $1")
            .bind(team_id)
            .fetch_one(&st.pool)
            .await?;
    let members: Vec<(String, Option<String>)> = sqlx::query_as(
        "SELECT u.email::text, u.name FROM team_memberships tm JOIN users u ON u.id = tm.user_id
         WHERE tm.team_id = $1 AND tm.role <> 'guest' AND u.id <> $2 AND NOT u.totp_enabled",
    )
    .bind(team_id)
    .bind(u.user_id)
    .fetch_all(&st.pool)
    .await?;
    let setup = format!("{}/settings/security?__team={ident}", st.web.base_url);
    for (email, name) in members {
        let _ = pl_mail::enqueue(
            &st.pool,
            &pl_mail::templates::force_2fa_enabled(
                &st.web.mail_ctx(),
                &email,
                name.as_deref(),
                &team_name,
                &u.email,
                &setup,
            ),
        )
        .await;
    }
    Ok(Json(user_teams_json(&st.pool, u.user_id).await?))
}

#[derive(Deserialize)]
struct PasswordBody {
    password: String,
}

async fn disable_force_2fa(
    State(st): State<AppState>,
    CurrentUser(u): CurrentUser,
    Path(team): Path<String>,
    Json(b): Json<PasswordBody>,
) -> ApiResult {
    let (team_id, _, _) = require_team(&st, &u, &team, true).await?;
    let hash: Option<String> = sqlx::query_scalar("SELECT password_hash FROM users WHERE id = $1")
        .bind(u.user_id)
        .fetch_one(&st.pool)
        .await?;
    if !crate::crypto::verify_password(b.password, hash).await {
        return Err(ApiError::field("password", "Incorrect password provided."));
    }
    set_force_2fa(&st, team_id, false).await?;
    Ok(Json(user_teams_json(&st.pool, u.user_id).await?))
}
