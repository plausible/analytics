//! API keys, stored exactly like Plausible CE (`api_keys`): sha256(secret_key_base <> key) as
//! lowercase hex, a 6-char prefix, an owner `user_id`, optional `team_id`, and scopes.
//! Keys from a CE database keep working, and keys made here work in CE.

use pl_db::sqlx::{self, PgPool};
use sha2::{Digest, Sha256};

pub const STATS_SCOPE: &str = "stats:read:*";

pub fn hash_key(secret_key_base: &str, key: &str) -> String {
    let mut h = Sha256::new();
    h.update(secret_key_base.as_bytes());
    h.update(key.as_bytes());
    hex::encode(h.finalize())
}

/// CE generates 64 url-safe chars; 48 random bytes as hex is 96 chars, still accepted by CE.
pub fn generate_key() -> String {
    let bytes: [u8; 32] = std::array::from_fn(|_| rand::random::<u8>());
    hex::encode(bytes)
}

/// Creates a stats key owned by `user_id` (scoped to `team_id` when given); returns the key.
pub async fn create_api_key(
    pool: &PgPool,
    secret_key_base: &str,
    user_id: i64,
    team_id: Option<i64>,
    name: &str,
) -> anyhow::Result<String> {
    let key = generate_key();
    ensure_api_key(pool, secret_key_base, user_id, team_id, name, &key).await?;
    Ok(key)
}

/// Registers a key supplied by the operator (e.g. `ADMIN_API_KEY`) if it is new.
pub async fn ensure_api_key(
    pool: &PgPool,
    secret_key_base: &str,
    user_id: i64,
    team_id: Option<i64>,
    name: &str,
    key: &str,
) -> anyhow::Result<()> {
    sqlx::query(
        "INSERT INTO api_keys (user_id, team_id, name, key_prefix, key_hash, scopes, inserted_at, updated_at)
         VALUES ($1, $2, $3, $4, $5, ARRAY[$6], now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')
         ON CONFLICT (key_hash) DO NOTHING",
    )
    .bind(user_id)
    .bind(team_id)
    .bind(name)
    .bind(key.get(..6).unwrap_or(""))
    .bind(hash_key(secret_key_base, key))
    .bind(STATS_SCOPE)
    .execute(pool)
    .await?;
    Ok(())
}

#[derive(Debug, PartialEq)]
pub enum KeyCheck {
    InvalidKey,
    /// Key is valid but its owner cannot see this site (or it does not exist).
    NoAccess,
    Ok,
}

/// As CE's `AuthorizePublicAPI`: the key must exist with the stats scope, a team-scoped key
/// only reaches that team's sites, and the owner must be a team member (not guest) of the
/// site's team or a guest of that site.
pub async fn check_key_for_site(
    pool: &PgPool,
    secret_key_base: &str,
    key: &str,
    site_id: i64,
) -> anyhow::Result<KeyCheck> {
    let hash = hash_key(secret_key_base, key);
    let row: Option<(bool,)> = sqlx::query_as(
        "SELECT EXISTS (
           SELECT 1 FROM sites s
           WHERE s.id = $2 AND (k.team_id IS NULL OR k.team_id = s.team_id) AND (
             EXISTS (SELECT 1 FROM team_memberships tm
                     WHERE tm.user_id = k.user_id AND tm.team_id = s.team_id AND tm.role <> 'guest')
             OR EXISTS (SELECT 1 FROM guest_memberships gm
                        JOIN team_memberships tm ON tm.id = gm.team_membership_id
                        WHERE tm.user_id = k.user_id AND gm.site_id = s.id)))
         FROM api_keys k WHERE k.key_hash = $1 AND $3 = ANY(k.scopes)",
    )
    .bind(hash)
    .bind(site_id)
    .bind(STATS_SCOPE)
    .fetch_optional(pool)
    .await?;
    Ok(match row {
        None => KeyCheck::InvalidKey,
        Some((false,)) => KeyCheck::NoAccess,
        Some((true,)) => KeyCheck::Ok,
    })
}
