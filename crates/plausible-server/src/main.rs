//! plausible-rs: ultra-lean Plausible CE server on PostgreSQL only.
//!
//! Architectural highlights for >95% RAM reduction vs Elixir/BEAM:
//! - Default musl `mallocng` allocator (no mimalloc 32 MiB segment / per-thread arena overhead)
//! - Externalized static datasets (`locations.tsv.gz`, `ua_db.txt.gz`, SQL migrations) -> 0 bytes in `.rodata`
//! - Direct-`pread` MMDB GeoIP reader -> ~64 KB RAM even with 70 MB GeoLite2-City
//! - 3-tier UA engine (16 KB cache + zero-alloc fast-path + auto-unloading Matomo 6.3.2)
//! - 16-shard interned slab `SessionStore` (96 bytes/session, 0 bytes idle)
//! - Direct-to-COPY double-buffered byte writer (0 struct clones, shrinks to 0 bytes idle)
//! - Bounded 1 MB single-flight + SWR dashboard cache with shared `total_visitors`

#![allow(clippy::type_complexity, clippy::too_many_arguments)]

mod access;
mod accounts;
mod api;
mod auth;
mod ce_stats;
mod config;
mod crypto;
mod csv_export;
mod favicon;
mod geo_names;
mod geoip;
mod gsc;
mod io_routes;
mod plugins_api;
mod query_v2;
mod remote_ip;
mod reports;
mod segments;
mod share;
mod sites;
mod static_files;
mod stats_cache;
mod teams;
mod web;

pub const PRODUCT_NAME: &str = "Plausible CE";

use std::collections::HashMap;
use std::sync::{Arc, RwLock};
use std::time::Duration;

use pl_ingest::pipeline::{Ingestor, Salts};
use pl_ingest::sessions::SessionStore;

fn main() -> anyhow::Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "info,sqlx=warn".into()),
        )
        .init();

    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("password-strength") => return accounts::password_strength_cli(),
        Some("healthcheck") => return healthcheck(),
        Some("clear-cache") => return clear_cache_cli(),
        _ => {}
    }

    let cfg = config::Config::from_env()?;
    tokio::runtime::Builder::new_multi_thread()
        .worker_threads(cfg.worker_threads)
        .thread_stack_size(128 * 1024)
        .max_blocking_threads(2)
        .enable_all()
        .build()?
        .block_on(run(cfg, args))
}

async fn run(cfg: config::Config, args: Vec<String>) -> anyhow::Result<()> {
    // Handle `db createdb` / `db migrate` / `createdb` / `migrate` cleanly for CE-compatible compose scripts.
    if args.first().map(String::as_str) == Some("db") {
        match args.get(1).map(String::as_str) {
            Some("createdb") => {
                pl_db::ensure_database(&cfg.database_url).await?;
                return Ok(());
            }
            Some("migrate") => {
                let pool = pl_db::connect(&cfg.database_url, 2).await?;
                pl_db::migrate(&pool).await?;
                pl_db::ensure_partitions(&pool, 3).await?;
                if let Err(e) =
                    pl_db::locations::seed(&pool, cfg.geonames_source_file.as_deref()).await
                {
                    tracing::warn!(error = %e, "location_data not loaded");
                }
                pool.close().await;
                return Ok(());
            }
            Some(other) => anyhow::bail!("unknown db subcommand {other}"),
            None => anyhow::bail!("usage: db <createdb|migrate>"),
        }
    }

    let _ = pl_db::ensure_database(&cfg.database_url).await;
    let pool = pl_db::connect(&cfg.database_url, cfg.db_pool_size).await?;
    pl_db::migrate(&pool).await?;
    pl_db::ensure_partitions(&pool, 3).await?;

    match args.first().map(String::as_str) {
        Some("create-site") => {
            let domain = args
                .get(1)
                .ok_or_else(|| anyhow::anyhow!("usage: create-site <domain> [timezone] [--public] [--bench-goals]"))?;
            let mut tz = "Etc/UTC";
            let mut make_public = false;
            let mut bench_goals = false;
            for a in args.iter().skip(2) {
                match a.as_str() {
                    "--public" => make_public = true,
                    "--bench-goals" => bench_goals = true,
                    other if !other.starts_with("--") => tz = other,
                    _ => {}
                }
            }
            let (_, team_id) = bootstrap_owner(&pool, &cfg).await?;
            let site = pl_db::create_site(&pool, domain, tz, Some(team_id)).await?;
            if make_public {
                pl_db::sqlx::query("UPDATE sites SET public = true WHERE id = $1")
                    .bind(site.id)
                    .execute(&pool)
                    .await?;
            }
            if bench_goals {
                let _ = pl_db::sqlx::query(
                    "INSERT INTO goals (site_id, event_name, display_name, inserted_at, updated_at)
                     VALUES ($1, 'Signup', 'Signup', now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')
                     ON CONFLICT DO NOTHING",
                )
                .bind(site.id)
                .execute(&pool)
                .await;
                let _ = pl_db::sqlx::query(
                    "INSERT INTO goals (site_id, page_path, display_name, inserted_at, updated_at)
                     VALUES ($1, '/pricing', 'Visit /pricing', now() AT TIME ZONE 'UTC', now() AT TIME ZONE 'UTC')
                     ON CONFLICT DO NOTHING",
                )
                .bind(site.id)
                .execute(&pool)
                .await;
            }
            pl_db::notify_sites_changed(&pool).await?;
            println!("{}", serde_json::to_string(&site)?);
            pool.close().await;
            return Ok(());
        }
        Some("create-api-key") => {
            let name = args.get(1).map(String::as_str).unwrap_or("default");
            let (user_id, _) = bootstrap_owner(&pool, &cfg).await?;
            let key =
                auth::create_api_key(&pool, &cfg.secret_key_base, user_id, None, name).await?;
            println!("{key}");
            pool.close().await;
            return Ok(());
        }
        Some("migrate") => {
            if let Err(e) =
                pl_db::locations::seed(&pool, cfg.geonames_source_file.as_deref()).await
            {
                tracing::warn!(error = %e, "location_data not loaded");
            }
            pool.close().await;
            return Ok(());
        }
        Some(other) if other != "serve" && other != "run" => {
            anyhow::bail!("unknown command {other}")
        }
        _ => {}
    }

    // Seed location_data in background (no-op with 0 file I/O when already populated!).
    {
        let (pool, file) = (pool.clone(), cfg.geonames_source_file.clone());
        tokio::spawn(async move {
            if let Err(e) = pl_db::locations::seed(&pool, file.as_deref()).await {
                tracing::warn!(error = %e, "location_data not loaded");
            }
        });
    }

    bootstrap(&pool, &cfg).await?;

    let sites: pl_ingest::SiteMap = Arc::new(RwLock::new(HashMap::new()));
    refresh_sites(&pool, &sites).await?;
    let (current, previous) = pl_db::rotate_and_fetch_salts(&pool, rand::random()).await?;

    if let Some(url) = &cfg.base_url {
        tracing::info!(base_url = %url, "starting");
    }
    let unused: Vec<&str> = config::NOT_YET_USED
        .iter()
        .copied()
        .filter(|k| std::env::var(k).is_ok_and(|v| !v.trim().is_empty()))
        .collect();
    if !unused.is_empty() {
        tracing::warn!(
            ?unused,
            "these Plausible CE settings are not supported yet and are ignored"
        );
    }

    let geo = pl_ingest::geo::Geo::default();
    geoip::start(&cfg, geo.clone());

    let sessions = Arc::new(SessionStore::new(cfg.session_cache_size));
    let (writer, writer_join) = pl_db::writer::spawn(pool.clone(), Default::default());
    {
        let sessions_for_drain = sessions.clone();
        writer.set_session_drain(Arc::new(move |buf: &mut Vec<u8>| {
            sessions_for_drain.drain_dirty_into(buf)
        }));
    }

    let ingestor = Arc::new(Ingestor {
        sites: sites.clone(),
        salts: RwLock::new(Salts { current, previous }),
        sessions,
        writer,
        geo,
        places_seen: Default::default(),
    });

    let base_url = cfg
        .base_url
        .clone()
        .unwrap_or_else(|| {
            format!(
                "http://localhost:{}",
                cfg.listen.rsplit(':').next().unwrap_or("8000")
            )
        })
        .trim_end_matches('/')
        .to_string();
    let base_host = url::Url::parse(&base_url)
        .ok()
        .and_then(|u| u.host_str().map(str::to_string))
        .unwrap_or_else(|| "localhost".into());
    let mailer = Arc::new(pl_mail::Mailer::from_env(&base_host)?);
    let web = Arc::new(web::WebConfig {
        secure_cookies: base_url.starts_with("https://"),
        base_url,
        registration: cfg.registration,
        email_verification: cfg.email_verification,
        vault: crypto::Vault::from_env(&cfg.secret_key_base)?,
        mailer_configured: mailer.is_configured(),
        limiter: Default::default(),
    });

    let stats_cache = stats_cache::StatsCache::new(stats_cache::CacheConfig::default());

    let state = api::AppState {
        pool: pool.clone(),
        ingestor: ingestor.clone(),
        stats_cache: stats_cache.clone(),
        secret_key_base: cfg.secret_key_base.clone(),
        trust_cdn_country: cfg.trust_cdn_country,
        web,
        statics: Arc::new(static_files::StaticConfig::from_env()),
    };

    let mut runner = pl_db::jobs::Runner::new(pool.clone());
    pl_mail::register_worker(&mut runner, mailer);
    sites::register_workers(&mut runner, pool.clone());
    pl_io::register_workers(
        &mut runner,
        pool.clone(),
        pl_io::workers::IoConfig::from_env(),
    );
    reports::register_workers(&mut runner, state.clone());
    let jobs = runner.spawn();
    let cron = {
        let st = state.clone();
        tokio::spawn(async move {
            let mut cron = reports::Cron::new();
            loop {
                tokio::time::sleep(Duration::from_secs(60)).await;
                cron.tick(&st).await;
            }
        })
    };

    let bg = spawn_background(pool.clone(), sites, ingestor.clone(), stats_cache);

    let listener = tokio::net::TcpListener::bind(&cfg.listen).await?;
    tracing::info!(addr = %cfg.listen, "listening");
    axum::serve(
        listener,
        api::router(state).into_make_service_with_connect_info::<std::net::SocketAddr>(),
    )
    .with_graceful_shutdown(shutdown_signal())
    .await?;

    tracing::info!("shutting down; flushing buffers");
    bg.abort();
    jobs.abort();
    cron.abort();
    ingestor.writer.close();
    let _ = tokio::time::timeout(Duration::from_secs(10), writer_join).await;
    pool.close().await;
    Ok(())
}

async fn bootstrap(pool: &pl_db::sqlx::PgPool, cfg: &config::Config) -> anyhow::Result<()> {
    let entries: Vec<&str> = cfg
        .sites
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    if entries.is_empty() && cfg.admin_api_key.is_none() {
        return Ok(());
    }
    let (user_id, team_id) = bootstrap_owner(pool, cfg).await?;
    for entry in entries {
        let (domain, tz) = entry.split_once(':').unwrap_or((entry, "Etc/UTC"));
        pl_db::create_site(pool, domain.trim(), tz.trim(), Some(team_id)).await?;
        tracing::info!(domain, "site ready");
    }
    if let Some(key) = cfg.admin_api_key.as_deref() {
        auth::ensure_api_key(pool, &cfg.secret_key_base, user_id, None, "admin", key).await?;
    }
    Ok(())
}

async fn bootstrap_owner(
    pool: &pl_db::sqlx::PgPool,
    cfg: &config::Config,
) -> anyhow::Result<(i64, i64)> {
    if let Some(email) = cfg.admin_email.as_deref() {
        return pl_db::ensure_owner(pool, email, "Admin").await;
    }
    let existing: Option<(i64, i64)> = pl_db::sqlx::query_as(
        "SELECT user_id, team_id FROM team_memberships WHERE role = 'owner' ORDER BY id LIMIT 1",
    )
    .fetch_optional(pool)
    .await?;
    match existing {
        Some(x) => Ok(x),
        None => pl_db::ensure_owner(pool, "admin@localhost", "Admin").await,
    }
}

fn server_port() -> u16 {
    std::env::var("PORT")
        .or_else(|_| std::env::var("HTTP_PORT"))
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(8000)
}

fn healthcheck() -> anyhow::Result<()> {
    use std::io::{Read, Write};
    let mut s = std::net::TcpStream::connect(("127.0.0.1", server_port()))?;
    s.set_read_timeout(Some(Duration::from_secs(3)))?;
    s.write_all(b"GET /api/system/health/ready HTTP/1.0\r\nHost: localhost\r\n\r\n")?;
    let mut buf = [0u8; 16];
    s.read_exact(&mut buf[..12])?;
    if &buf[9..12] == b"200" {
        Ok(())
    } else {
        anyhow::bail!("unhealthy")
    }
}

fn clear_cache_cli() -> anyhow::Result<()> {
    use std::io::{Read, Write};
    let mut s = std::net::TcpStream::connect(("127.0.0.1", server_port()))?;
    s.set_read_timeout(Some(Duration::from_secs(3)))?;
    s.write_all(b"POST /_internal/clear-cache HTTP/1.0\r\nHost: localhost\r\nContent-Length: 0\r\n\r\n")?;
    let mut buf = [0u8; 16];
    let _ = s.read(&mut buf);
    Ok(())
}

async fn refresh_sites(
    pool: &pl_db::sqlx::PgPool,
    sites: &pl_ingest::SiteMap,
) -> anyhow::Result<()> {
    let fresh: HashMap<_, _> = pl_db::load_sites(pool)
        .await?
        .into_iter()
        .map(|s| (s.domain.clone(), s))
        .collect();
    *sites.write().unwrap() = fresh;
    Ok(())
}

fn spawn_background(
    pool: pl_db::sqlx::PgPool,
    sites: pl_ingest::SiteMap,
    ingestor: Arc<Ingestor>,
    stats_cache: Arc<stats_cache::StatsCache>,
) -> tokio::task::JoinHandle<()> {
    let (lpool, lsites) = (pool.clone(), sites.clone());
    tokio::spawn(async move {
        loop {
            let res: anyhow::Result<()> = async {
                let mut l = pl_db::sqlx::postgres::PgListener::connect_with(&lpool).await?;
                l.listen(pl_db::SITES_CHANNEL).await?;
                loop {
                    l.recv().await?;
                    refresh_sites(&lpool, &lsites).await?;
                }
            }
            .await;
            if let Err(e) = res {
                tracing::debug!(error = %e, "site listener reconnecting");
            }
            tokio::time::sleep(Duration::from_secs(10)).await;
        }
    });

    tokio::spawn(async move {
        let mut ticks: u64 = 0;
        let mut interval = tokio::time::interval(Duration::from_secs(60));
        interval.tick().await; // skip immediate first tick
        loop {
            interval.tick().await;
            ticks += 1;

            // Unload Matomo UA DB if unused for 30s, evict idle sessions & expired stats cache!
            pl_ingest::ua::maybe_unload(Duration::from_secs(30));
            let now_unix = time::OffsetDateTime::now_utc().unix_timestamp();
            ingestor
                .sessions
                .evict_idle(now_unix, Some(&ingestor.writer));
            stats_cache.evict_expired();

            if let Err(e) = refresh_sites(&pool, &sites).await {
                tracing::warn!(error = %e, "site cache refresh failed");
            }
            // Rotate salts & ensure partitions once per hour (every 60 ticks).
            if ticks % 60 == 0 {
                match pl_db::rotate_and_fetch_salts(&pool, rand::random()).await {
                    Ok((current, previous)) => {
                        let mut s = ingestor.salts.write().unwrap();
                        s.current = current;
                        s.previous = previous;
                    }
                    Err(e) => tracing::warn!(error = %e, "salt refresh failed"),
                }
                if let Err(e) = pl_db::ensure_partitions(&pool, 3).await {
                    tracing::warn!(error = %e, "partition check failed");
                }
            }
        }
    })
}

async fn shutdown_signal() {
    let ctrl_c = tokio::signal::ctrl_c();
    #[cfg(unix)]
    let term = async {
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
            .expect("signal handler")
            .recv()
            .await;
    };
    #[cfg(not(unix))]
    let term = std::future::pending::<()>();
    tokio::select! { _ = ctrl_c => {}, _ = term => {} }
}
