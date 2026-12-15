//! Environment configuration. Names follow Plausible CE where an equivalent exists.

pub struct Config {
    pub database_url: String,
    pub listen: String,
    pub secret_key_base: String,
    pub db_pool_size: u32,
    pub worker_threads: usize,
    pub session_cache_size: usize,
    pub trust_cdn_country: bool,
    pub sites: String,
    pub base_url: Option<String>,
    pub maxmind_license_key: Option<String>,
    pub maxmind_edition: String,
    /// CE's `GEONAMES_SOURCE_FILE`: a bigger GeoNames city list for city names.
    pub geonames_source_file: Option<String>,
    pub ip_geolocation_db: Option<String>,
    pub persistent_cache_dir: std::path::PathBuf,
    pub admin_api_key: Option<String>,
    pub admin_email: Option<String>,
    pub registration: crate::web::Registration,
    pub email_verification: bool,
}

fn env_or(key: &str, default: &str) -> String {
    std::env::var(key).unwrap_or_else(|_| default.to_string())
}

fn non_empty(key: &str) -> Option<String> {
    std::env::var(key)
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
}

/// Plausible CE variables that are accepted but have no effect yet, because the feature
/// is not ported. Logged once at start so nobody assumes they work.
pub const NOT_YET_USED: &[&str] = &["CLICKHOUSE_DATABASE_URL"];

impl Config {
    pub fn from_env() -> anyhow::Result<Self> {
        let secret_key_base = std::env::var("SECRET_KEY_BASE")
            .map_err(|_| anyhow::anyhow!("SECRET_KEY_BASE is required (same value as your CE install to keep API keys valid)"))?;
        if secret_key_base.len() < 64 {
            anyhow::bail!("SECRET_KEY_BASE must be at least 64 bytes");
        }
        let port = non_empty("PORT")
            .or_else(|| non_empty("HTTP_PORT"))
            .unwrap_or_else(|| "8000".to_string());
        let default_workers = std::thread::available_parallelism()
            .map(|n| n.get().clamp(2, 4))
            .unwrap_or(2);
        let default_pool = non_empty("DATABASE_POOL_SIZE")
            .or_else(|| non_empty("STATS_POOL_SIZE"))
            .unwrap_or_else(|| "10".to_string());
        Ok(Self {
            database_url: non_empty("DATABASE_URL").unwrap_or_else(|| {
                "postgres://postgres:postgres@localhost:5432/plausible".to_string()
            }),
            listen: env_or(
                "LISTEN_ADDR",
                &format!("{}:{port}", env_or("LISTEN_IP", "0.0.0.0")),
            ),
            secret_key_base,
            db_pool_size: default_pool.parse()?,
            worker_threads: non_empty("WORKER_THREADS")
                .map(|v| v.parse())
                .transpose()?
                .unwrap_or(default_workers),
            session_cache_size: env_or("SESSION_CACHE_SIZE", "60000").parse()?,
            sites: env_or("SITES", ""),
            base_url: match non_empty("BASE_URL") {
                // CE requires a scheme; a bare host is the most common mistake.
                Some(u) if !u.contains("://") => {
                    anyhow::bail!("BASE_URL must start with http:// or https:// (got {u:?})")
                }
                other => other,
            },
            maxmind_license_key: non_empty("MAXMIND_LICENSE_KEY"),
            maxmind_edition: non_empty("MAXMIND_EDITION").unwrap_or_else(|| "GeoLite2-City".into()),
            geonames_source_file: non_empty("GEONAMES_SOURCE_FILE"),
            ip_geolocation_db: non_empty("IP_GEOLOCATION_DB"),
            persistent_cache_dir: non_empty("PERSISTENT_CACHE_DIR")
                .unwrap_or_else(|| "/var/lib/plausible".into())
                .into(),
            admin_email: non_empty("ADMIN_EMAIL"),
            // CE default is invite_only.
            registration: match non_empty("DISABLE_REGISTRATION")
                .as_deref()
                .unwrap_or("invite_only")
            {
                "true" | "1" => crate::web::Registration::Closed,
                "false" | "0" => crate::web::Registration::Open,
                "invite_only" => crate::web::Registration::InviteOnly,
                other => anyhow::bail!(
                    "DISABLE_REGISTRATION must be true, false or invite_only, got {other:?}"
                ),
            },
            email_verification: matches!(
                non_empty("ENABLE_EMAIL_VERIFICATION").as_deref(),
                Some("true" | "1")
            ),
            admin_api_key: std::env::var("ADMIN_API_KEY")
                .ok()
                .filter(|k| k.len() >= 32),
            trust_cdn_country: matches!(
                env_or("TRUST_CDN_COUNTRY_HEADER", "false").as_str(),
                "true" | "1"
            ),
        })
    }
}
