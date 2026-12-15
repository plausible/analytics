//! Postgres access: ultra-lean pool, master-compatible CE + analytics migrations,
//! partitions, salts, site cache and the direct-to-COPY batched writer.

pub mod copy;
pub mod jobs;
pub mod locations;
pub mod writer;

use std::path::{Path, PathBuf};
use std::time::Duration;

use pl_core::Site;
use sqlx::postgres::{PgConnectOptions, PgPoolOptions};
use sqlx::{ConnectOptions, PgPool};

pub use sqlx;

/// Opens an ultra-lean connection pool: `min_connections(0)` and short idle timeout let
/// idle Postgres connections close completely so both app and Postgres idle RAM stay tiny.
pub async fn connect(url: &str, max_connections: u32) -> anyhow::Result<PgPool> {
    let stmt_cap: usize = match std::env::var("DATABASE_PREPARE").as_deref() {
        Ok("unnamed") => 0,
        _ => 16,
    };
    let opts: PgConnectOptions = url
        .parse::<PgConnectOptions>()
        .map_err(|e| {
            anyhow::anyhow!(
                "DATABASE_URL is not a valid Postgres URL ({e}); expected \
                 postgres://user:password@host:5432/dbname, with special characters in the \
                 password percent-encoded"
            )
        })?
        .statement_cache_capacity(stmt_cap)
        .log_statements(tracing::log::LevelFilter::Trace);
    let mut attempt = 0;
    let pool = loop {
        let res = PgPoolOptions::new()
            .max_connections(max_connections)
            .min_connections(0)
            .idle_timeout(Duration::from_secs(30))
            .connect_with(opts.clone())
            .await;
        match res {
            Ok(p) => break p,
            Err(e) if attempt < 30 => {
                attempt += 1;
                tracing::warn!(error = %e, attempt, "database not ready; retrying in 2 s");
                tokio::time::sleep(Duration::from_secs(2)).await;
            }
            Err(e) => return Err(e.into()),
        }
    };
    Ok(pool)
}

/// Ensures the target database in `DATABASE_URL` exists (like `/entrypoint.sh db createdb`).
pub async fn ensure_database(url: &str) -> anyhow::Result<()> {
    let opts: PgConnectOptions = url.parse()?;
    let db_name = opts.get_database().unwrap_or("plausible").to_string();
    // Try connecting directly first; if it works, nothing to do.
    if PgPoolOptions::new()
        .max_connections(1)
        .acquire_timeout(Duration::from_secs(3))
        .connect_with(opts.clone())
        .await
        .is_ok()
    {
        return Ok(());
    }
    let admin_opts = opts.database("postgres");
    let admin = PgPoolOptions::new()
        .max_connections(1)
        .connect_with(admin_opts)
        .await?;
    let exists: bool = sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM pg_database WHERE datname = $1)")
        .bind(&db_name)
        .fetch_one(&admin)
        .await?;
    if !exists {
        let quoted = db_name.replace('"', "\"\"");
        sqlx::query(&format!("CREATE DATABASE \"{quoted}\""))
            .execute(&admin)
            .await?;
        tracing::info!(db = %db_name, "created database");
    }
    admin.close().await;
    Ok(())
}

pub const MIN_POSTGRES: i32 = 120000;
/// Newest CE (Ecto) migration that `0000_ce_schema.sql` corresponds to.
pub const CE_SCHEMA_VERSION: i64 = 20251211110619;
/// Newest analytics migration version (`ingest_schema_migrations`).
pub const INGEST_SCHEMA_VERSION: i64 = 20251215000000;

fn sql_dir() -> anyhow::Result<PathBuf> {
    if let Ok(dir) = std::env::var("PL_SQL_DIR") {
        let p = PathBuf::from(dir);
        if p.exists() {
            return Ok(p);
        }
    }
    for candidate in ["/static/sql", "crates/pl-db/sql", "sql"] {
        let p = Path::new(candidate);
        if p.exists() {
            return Ok(p.to_path_buf());
        }
    }
    anyhow::bail!("SQL migration directory not found (checked PL_SQL_DIR, /static/sql, crates/pl-db/sql)")
}

fn read_sql_statements(path: &Path) -> anyhow::Result<Vec<String>> {
    let raw = std::fs::read_to_string(path)
        .map_err(|e| anyhow::anyhow!("reading {}: {e}", path.display()))?;
    let mut out = Vec::new();
    let mut cur = String::new();
    for line in raw.lines() {
        if line.trim() == "-- statement" {
            let s = cur.trim();
            if !s.is_empty() {
                out.push(s.to_string());
            }
            cur.clear();
        } else {
            cur.push_str(line);
            cur.push('\n');
        }
    }
    let s = cur.trim();
    if !s.is_empty() {
        out.push(s.to_string());
    }
    Ok(out)
}

/// Runs migrations matching Plausible CE v3.2.2 + `master` Postgres-only analytics schema.
///
/// - On a fresh database: applies `0000_ce_schema.sql` (populates `schema_migrations` up to
///   `20251211110619`), then applies `0001`..`0005` analytics migrations and records them in
///   `ingest_schema_migrations`.
/// - On an existing `master` / Plausible CE database: adopts `users`/`sites`/`events_v2_raw`/
///   `sessions_v2_raw` in place without losing a single row!
pub async fn migrate(pool: &PgPool) -> anyhow::Result<()> {
    let version: String = sqlx::query_scalar("SHOW server_version_num")
        .fetch_one(pool)
        .await?;
    let num: i32 = version.trim().parse().unwrap_or(0);
    if num < MIN_POSTGRES {
        let full: String = sqlx::query_scalar("SHOW server_version")
            .fetch_one(pool)
            .await
            .unwrap_or_default();
        anyhow::bail!(
            "Postgres {full} is too old: plausible-rs needs Postgres 12 or newer \
             (16 or 17 recommended)"
        );
    }

    let dir = sql_dir()?;

    // 1. CE app schema (users, sites, teams, goals, funnels, etc.)
    let has_users: bool = sqlx::query_scalar("SELECT to_regclass('public.users') IS NOT NULL")
        .fetch_one(pool)
        .await?;
    if !has_users {
        let ce_sql = std::fs::read_to_string(dir.join("0000_ce_schema.sql"))?;
        sqlx::raw_sql(&ce_sql).execute(pool).await?;
        tracing::info!("initialized Plausible CE v3.2.2 app schema");
    } else {
        let ce_ver: Option<i64> =
            sqlx::query_scalar("SELECT max(version) FROM schema_migrations")
                .fetch_optional(pool)
                .await
                .ok()
                .flatten();
        tracing::info!(?ce_ver, "adopted existing Plausible CE database");
    }

    // 2. Analytics schema (ingest_schema_migrations)
    sqlx::query(
        "CREATE TABLE IF NOT EXISTS ingest_schema_migrations (
            version bigint PRIMARY KEY,
            inserted_at timestamp(0) WITHOUT TIME ZONE DEFAULT (now() AT TIME ZONE 'UTC')
        )",
    )
    .execute(pool)
    .await?;

    let applied: Vec<i64> =
        sqlx::query_scalar("SELECT version FROM ingest_schema_migrations")
            .fetch_all(pool)
            .await?;

    // 20251212000000: core analytics schema + ClickHouse compat functions
    if !applied.contains(&20251212000000) {
        for file in ["0001_analytics_schema.sql", "0002_clickhouse_compat.sql"] {
            for stmt in read_sql_statements(&dir.join(file))? {
                sqlx::raw_sql(&stmt).execute(pool).await?;
            }
        }
        record_ingest_migration(pool, 20251212000000).await?;
    }

    // 20251212000001: mark location_data population ledger (actual streaming load runs cleanly)
    if !applied.contains(&20251212000001) {
        record_ingest_migration(pool, 20251212000001).await?;
    }

    // 20251214000000: drop legacy fork tables if upgrading from an older rust-archive DB
    if !applied.contains(&20251214000000) {
        drop_legacy_fork_tables(pool).await?;
        record_ingest_migration(pool, 20251214000000).await?;
    }

    // 20251214100000: inlinable to_timezone / from_timezone / substring helpers
    if !applied.contains(&20251214100000) {
        for stmt in read_sql_statements(&dir.join("0003_inlinable_functions.sql"))? {
            sqlx::raw_sql(&stmt).execute(pool).await?;
        }
        record_ingest_migration(pool, 20251214100000).await?;
    }

    // 20251214110000: NULL empty custom-prop arrays
    if !applied.contains(&20251214110000) {
        for stmt in read_sql_statements(&dir.join("0004_null_empty_props.sql"))? {
            sqlx::raw_sql(&stmt).execute(pool).await?;
        }
        record_ingest_migration(pool, 20251214110000).await?;
    }

    // 20251215000000: any_value aggregate on Postgres < 16
    if !applied.contains(&20251215000000) {
        for stmt in read_sql_statements(&dir.join("0005_any_value_before_pg16.sql"))? {
            sqlx::raw_sql(&stmt).execute(pool).await?;
        }
        record_ingest_migration(pool, 20251215000000).await?;
    }

    Ok(())
}

async fn record_ingest_migration(pool: &PgPool, version: i64) -> anyhow::Result<()> {
    sqlx::query(
        "INSERT INTO ingest_schema_migrations (version, inserted_at)
         VALUES ($1, now() AT TIME ZONE 'UTC') ON CONFLICT (version) DO NOTHING",
    )
    .bind(version)
    .execute(pool)
    .await?;
    Ok(())
}

async fn drop_legacy_fork_tables(pool: &PgPool) -> anyhow::Result<()> {
    let _ = sqlx::query("DROP TRIGGER IF EXISTS sites_canonical_tz ON sites")
        .execute(pool)
        .await;
    for tbl in [
        "events_rust_backup",
        "sessions_rust_backup",
        "location_names",
        "acquisition_source_categories",
        "acquisition_paid_sources",
        "_sqlx_migrations",
    ] {
        let _ = sqlx::query(&format!("DROP TABLE IF EXISTS {tbl} CASCADE"))
            .execute(pool)
            .await;
    }
    let _ = sqlx::raw_sql(
        "DO $$
         DECLARE f regprocedure;
         BEGIN
           FOR f IN SELECT p.oid::regprocedure FROM pg_proc p
                    WHERE p.pronamespace = current_schema()::regnamespace
                      AND p.proname = ANY(ARRAY['pl_ensure_partitions','pl_acquisition_channel','pl_canonical_tz','pl_sites_canonical_tz'])
           LOOP
             EXECUTE format('DROP FUNCTION IF EXISTS %s CASCADE', f);
           END LOOP;
         END $$",
    )
    .execute(pool)
    .await;
    Ok(())
}

/// Ensures partitions exist for last month through `months_ahead` months ahead.
pub async fn ensure_partitions(pool: &PgPool, months_ahead: i32) -> anyhow::Result<()> {
    sqlx::query("SELECT plausible_ensure_partitions((now() - interval '1 month')::date, $1)")
        .bind(months_ahead)
        .execute(pool)
        .await?;
    Ok(())
}

/// Loads every site with its Shields rules (one query per rule table).
pub async fn load_sites(pool: &PgPool) -> anyhow::Result<Vec<Site>> {
    use std::collections::HashMap;
    let rows: Vec<(i64, String, String)> = sqlx::query_as("SELECT id, domain, timezone FROM sites")
        .fetch_all(pool)
        .await?;
    let mut shields: HashMap<i64, pl_core::Shields> = HashMap::new();
    let ips: Vec<(i64, String)> = sqlx::query_as(
        "SELECT site_id, host(inet) FROM shield_rules_ip WHERE action = 'deny' AND inet IS NOT NULL",
    )
    .fetch_all(pool)
    .await?;
    for (sid, ip) in ips {
        if let Ok(a) = ip.parse() {
            shields.entry(sid).or_default().ips.push(a);
        }
    }
    let countries: Vec<(i64, String)> = sqlx::query_as(
        "SELECT site_id, upper(country_code) FROM shield_rules_country WHERE action = 'deny'",
    )
    .fetch_all(pool)
    .await?;
    for (sid, cc) in countries {
        shields.entry(sid).or_default().countries.push(cc);
    }
    let pages: Vec<(i64, String)> = sqlx::query_as(
        "SELECT site_id, page_path_pattern FROM shield_rules_page WHERE action = 'deny'",
    )
    .fetch_all(pool)
    .await?;
    for (sid, re) in pages {
        shields
            .entry(sid)
            .or_default()
            .pages
            .push(pl_core::Glob::from_ce_regex(&re));
    }
    let hosts: Vec<(i64, String)> = sqlx::query_as(
        "SELECT site_id, hostname_pattern FROM shield_rules_hostname WHERE action = 'allow'",
    )
    .fetch_all(pool)
    .await?;
    for (sid, re) in hosts {
        shields
            .entry(sid)
            .or_default()
            .hostnames
            .get_or_insert_with(Vec::new)
            .push(pl_core::Glob::from_ce_regex(&re));
    }
    Ok(rows
        .into_iter()
        .map(|(id, domain, timezone)| {
            let mut s = Site::new(id, domain, timezone);
            if let Some(sh) = shields.remove(&id) {
                s.shields = std::sync::Arc::new(sh);
            }
            s
        })
        .collect())
}

/// Creates a site (or updates its timezone), owned by `team_id` when given.
pub async fn create_site(
    pool: &PgPool,
    domain: &str,
    timezone: &str,
    team_id: Option<i64>,
) -> anyhow::Result<Site> {
    let (id,): (i64,) = sqlx::query_as(
        "INSERT INTO sites (domain, timezone, team_id, inserted_at, updated_at)
         VALUES ($1, $2, $3, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')
         ON CONFLICT (domain) DO UPDATE SET timezone = EXCLUDED.timezone,
           team_id = COALESCE(sites.team_id, EXCLUDED.team_id), updated_at = EXCLUDED.updated_at
         RETURNING id",
    )
    .bind(domain)
    .bind(timezone)
    .bind(team_id)
    .fetch_one(pool)
    .await?;
    notify_sites_changed(pool).await?;
    Ok(Site::new(id, domain.into(), timezone.into()))
}

pub const SITES_CHANNEL: &str = "plausible_sites";

/// Tells running servers to reload their site cache now instead of at the next refresh.
pub async fn notify_sites_changed(pool: &PgPool) -> anyhow::Result<()> {
    sqlx::query("SELECT pg_notify($1, '')")
        .bind(SITES_CHANNEL)
        .execute(pool)
        .await?;
    Ok(())
}

/// Returns the newest salts (current, previous), creating today's if it is missing.
pub async fn rotate_and_fetch_salts(
    pool: &PgPool,
    fresh: [u8; 16],
) -> anyhow::Result<(Vec<u8>, Option<Vec<u8>>)> {
    let mut tx = pool.begin().await?;
    sqlx::query("SELECT pg_advisory_xact_lock(4242)")
        .execute(&mut *tx)
        .await?;
    let today: Option<(i64,)> = sqlx::query_as(
        "SELECT id FROM salts WHERE inserted_at >= date_trunc('day', now() AT TIME ZONE 'UTC') LIMIT 1",
    )
    .fetch_optional(&mut *tx)
    .await?;
    if today.is_none() {
        sqlx::query("INSERT INTO salts (salt, inserted_at) VALUES ($1, now() AT TIME ZONE 'UTC')")
            .bind(&fresh[..])
            .execute(&mut *tx)
            .await?;
        sqlx::query(
            "DELETE FROM salts WHERE id NOT IN (SELECT id FROM salts ORDER BY inserted_at DESC LIMIT 2)",
        )
        .execute(&mut *tx)
        .await?;
    }
    let rows: Vec<(Vec<u8>,)> =
        sqlx::query_as("SELECT salt FROM salts ORDER BY inserted_at DESC LIMIT 2")
            .fetch_all(&mut *tx)
            .await?;
    tx.commit().await?;
    let mut it = rows.into_iter().map(|r| r.0);
    let current = it.next().expect("salt inserted above");
    Ok((current, it.next()))
}

/// Finds or creates a user with this email plus their personal team.
pub async fn ensure_owner(pool: &PgPool, email: &str, name: &str) -> anyhow::Result<(i64, i64)> {
    let mut tx = pool.begin().await?;
    let user_id: i64 = sqlx::query_scalar(
        "INSERT INTO users (email, name, inserted_at, updated_at, email_verified)
         VALUES ($1, $2, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC', true)
         ON CONFLICT (email) DO UPDATE SET email = EXCLUDED.email RETURNING id",
    )
    .bind(email)
    .bind(name)
    .fetch_one(&mut *tx)
    .await?;
    let team_id: Option<i64> = sqlx::query_scalar(
        "SELECT team_id FROM team_memberships WHERE user_id = $1 AND role = 'owner'
         ORDER BY id LIMIT 1",
    )
    .bind(user_id)
    .fetch_optional(&mut *tx)
    .await?;
    let team_id = match team_id {
        Some(t) => t,
        None => {
            let t: i64 = sqlx::query_scalar(
                "INSERT INTO teams (name, inserted_at, updated_at)
                 VALUES ('My Personal Sites', now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')
                 RETURNING id",
            )
            .fetch_one(&mut *tx)
            .await?;
            sqlx::query(
                "INSERT INTO team_memberships (role, user_id, team_id, inserted_at, updated_at)
                 VALUES ('owner', $1, $2, now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')",
            )
            .bind(user_id)
            .bind(t)
            .execute(&mut *tx)
            .await?;
            t
        }
    };
    tx.commit().await?;
    Ok((user_id, team_id))
}
