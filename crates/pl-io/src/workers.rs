//! Job workers with CE's names and args, on `pl_db::jobs` (CE's `oban_jobs` table):
//! `Plausible.Workers.ExportAnalytics`, `ImportAnalytics` and `LocalImportAnalyticsCleaner`.

use std::path::{Path, PathBuf};
use std::sync::Arc;

use pl_db::jobs::{Enqueue, Job, Runner};
use serde_json::{json, Value};
use sqlx::PgPool;
use time::Date;

use crate::import::{self, PermanentError, Source, Upload};
use crate::{export, ga4, names};

pub const EXPORT_WORKER: &str = "Plausible.Workers.ExportAnalytics";
pub const EXPORT_QUEUE: &str = "analytics_exports";
/// CE sends export emails from a separate job so a mail failure never repeats an export.
pub const NOTIFY_EXPORT_WORKER: &str = "Plausible.Workers.NotifyExportedAnalytics";

#[derive(Clone)]
pub struct IoConfig {
    /// `$DATA_DIR` (CE: `/var/lib/plausible` in containers); exports and uploads live under it.
    pub data_dir: PathBuf,
    /// Google OAuth client for GA4 imports; `None` disables GA4.
    pub google: Option<ga4::OAuthClient>,
}

impl IoConfig {
    pub fn from_env() -> Self {
        let data_dir = std::env::var("DATA_DIR")
            .or_else(|_| std::env::var("PERSISTENT_CACHE_DIR"))
            .or_else(|_| std::env::var("DEFAULT_DATA_DIR"))
            .map(PathBuf::from)
            .unwrap_or_else(|_| std::env::temp_dir());
        Self {
            data_dir,
            google: ga4::OAuthClient::from_env(),
        }
    }
}

/// Registers the import/export workers on the server's single job runner.
pub fn register_workers(runner: &mut Runner, pool: PgPool, cfg: IoConfig) {
    let cfg = Arc::new(cfg);
    {
        let (pool, cfg) = (pool.clone(), cfg.clone());
        runner.register(EXPORT_WORKER, move |job| {
            let (pool, cfg) = (pool.clone(), cfg.clone());
            async move { perform_export(&pool, &cfg, job).await }
        });
    }
    {
        let (pool, cfg) = (pool.clone(), cfg.clone());
        runner.register(import::IMPORT_WORKER, move |job| {
            let (pool, cfg) = (pool.clone(), cfg.clone());
            async move { perform_import(&pool, &cfg, job).await }
        });
    }
    {
        let pool = pool.clone();
        runner.register(NOTIFY_EXPORT_WORKER, move |job| {
            let pool = pool.clone();
            async move { notify_exported(&pool, job).await }
        });
    }
    runner.register(import::CLEANER_WORKER, move |job| {
        let pool = pool.clone();
        async move { perform_cleanup(&pool, job).await }
    });
}

/// `Exports.schedule_local_export/2`. `Ok(None)` when the site has no events (`:no_data`).
pub async fn schedule_local_export(
    pool: &PgPool,
    cfg: &IoConfig,
    site_id: i64,
    email_to: &str,
) -> anyhow::Result<Option<i64>> {
    if !export::has_data(pool, site_id).await? {
        return Ok(None);
    }
    let local_path = export::local_export_path(&cfg.data_dir, site_id);
    let args = json!({
        "storage": "local",
        "site_id": site_id,
        "email_to": email_to,
        "local_path": local_path.to_string_lossy(),
    });
    let id = pl_db::jobs::enqueue(
        pool,
        Enqueue::new(EXPORT_QUEUE, EXPORT_WORKER, args).max_attempts(3),
    )
    .await?;
    Ok(Some(id))
}

/// State of the newest export job for the UI: "none" | "preparing" | "ready" | "failed".
#[derive(Debug, serde::Serialize)]
pub struct ExportStatus {
    pub status: &'static str,
    pub filename: Option<String>,
    pub size_bytes: Option<u64>,
    pub expires_at: Option<String>,
}

pub async fn export_status(
    pool: &PgPool,
    cfg: &IoConfig,
    site_id: i64,
) -> anyhow::Result<ExportStatus> {
    let last: Option<String> = sqlx::query_scalar(
        "SELECT state::text FROM oban_jobs WHERE worker = $1 AND (args ->> 'site_id')::bigint = $2
         ORDER BY id DESC LIMIT 1",
    )
    .bind(EXPORT_WORKER)
    .bind(site_id)
    .fetch_optional(pool)
    .await?;
    let running = matches!(
        last.as_deref(),
        Some("available" | "scheduled" | "executing" | "retryable")
    );
    if running {
        return Ok(ExportStatus {
            status: "preparing",
            filename: None,
            size_bytes: None,
            expires_at: None,
        });
    }
    if let Some((_, name, size)) = local_export(pool, cfg, site_id).await? {
        return Ok(ExportStatus {
            status: "ready",
            filename: Some(name),
            size_bytes: Some(size),
            expires_at: None,
        });
    }
    Ok(ExportStatus {
        status: if matches!(last.as_deref(), Some("discarded")) {
            "failed"
        } else {
            "none"
        },
        filename: None,
        size_bytes: None,
        expires_at: None,
    })
}

/// `Exports.get_local_export/3`: path, download name (from the file's mtime in the site's
/// timezone) and size.
pub async fn local_export(
    pool: &PgPool,
    cfg: &IoConfig,
    site_id: i64,
) -> anyhow::Result<Option<(PathBuf, String, u64)>> {
    let path = export::local_export_path(&cfg.data_dir, site_id);
    let Ok(meta) = std::fs::metadata(&path) else {
        return Ok(None);
    };
    let mtime = meta
        .modified()?
        .duration_since(std::time::UNIX_EPOCH)?
        .as_secs() as i64;
    let (domain, created_on): (String, Date) = sqlx::query_as(
        "SELECT domain, (to_timestamp($2) AT TIME ZONE timezone)::date FROM sites WHERE id = $1",
    )
    .bind(site_id)
    .bind(mtime as f64)
    .fetch_one(pool)
    .await?;
    Ok(Some((
        path,
        names::archive_filename(&domain, created_on),
        meta.len(),
    )))
}

pub fn delete_local_export(cfg: &IoConfig, site_id: i64) -> std::io::Result<()> {
    match std::fs::remove_file(export::local_export_path(&cfg.data_dir, site_id)) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e),
        _ => Ok(()),
    }
}

async fn perform_export(pool: &PgPool, cfg: &IoConfig, job: Job) -> anyhow::Result<()> {
    let site_id = job.args["site_id"]
        .as_i64()
        .ok_or_else(|| anyhow::anyhow!("export job without site_id"))?;
    let storage = job.args["storage"].as_str().unwrap_or("local");
    if storage != "local" {
        anyhow::bail!("export storage {storage:?} is not supported (only local)");
    }
    // honour the path CE stored in the job, so jobs queued by CE still land where it expects
    let data_dir = job.args["local_path"]
        .as_str()
        .and_then(|p| Path::new(p).parent()?.parent().map(Path::to_path_buf))
        .unwrap_or_else(|| cfg.data_dir.clone());
    let hb = heartbeat(pool.clone(), job.id);
    let res = export::export_to_local(pool, site_id, &data_dir).await;
    hb.abort();
    let last_attempt = job.attempt >= job.max_attempts;
    match &res {
        Ok(_) => notify_export(pool, &job.args, "success").await?,
        Err(_) if last_attempt => notify_export(pool, &job.args, "failure").await?,
        Err(_) => {}
    }
    res.map(|_| ())
}

fn base_url() -> String {
    std::env::var("BASE_URL")
        .unwrap_or_else(|_| "http://localhost:8000".into())
        .trim_end_matches('/')
        .to_string()
}

/// `Plausible.Workers.NotifyExportedAnalytics`: mails the export result.
async fn notify_exported(pool: &PgPool, job: Job) -> anyhow::Result<()> {
    let a = &job.args;
    let (Some(to), Some(site_id)) = (a["email_to"].as_str(), a["site_id"].as_i64()) else {
        return Ok(());
    };
    let domain: Option<String> = sqlx::query_scalar("SELECT domain FROM sites WHERE id = $1")
        .bind(site_id)
        .fetch_optional(pool)
        .await?;
    let Some(domain) = domain else { return Ok(()) };
    let name: Option<String> = sqlx::query_scalar("SELECT name FROM users WHERE email = $1")
        .bind(to)
        .fetch_optional(pool)
        .await?
        .flatten();
    let base = base_url();
    let c = pl_mail::templates::Ctx { base_url: &base };
    let email = if a["status"] == "success" {
        let url = format!("{base}/api/sites/{domain}/exports/latest/download");
        pl_mail::templates::export_success(&c, to, name.as_deref(), &domain, &url, None)
    } else {
        pl_mail::templates::export_failure(&c, to, name.as_deref(), &domain)
    };
    pl_mail::enqueue(pool, &email).await?;
    Ok(())
}

/// CE's `import_success` / `import_failure` mails to the user who started a CSV import.
async fn notify_import(pool: &PgPool, import_id: i64, success: bool) -> anyhow::Result<()> {
    type Row = (
        String,
        Option<String>,
        String,
        Option<String>,
        Date,
        Date,
        String,
    );
    let row: Option<Row> = sqlx::query_as(
        "SELECT u.email::text, u.name, s.domain, i.label, i.start_date, i.end_date, i.source
         FROM site_imports i JOIN sites s ON s.id = i.site_id JOIN users u ON u.id = i.imported_by_id
         WHERE i.id = $1",
    )
    .bind(import_id)
    .fetch_optional(pool)
    .await?;
    let Some((to, name, domain, label, start, end, source)) = row else {
        return Ok(());
    };
    if source != "csv" {
        return Ok(()); // GA4 mail templates are not ported yet
    }
    let fmt = |d: Date| format!("{} {} {}", d.day(), &d.month().to_string()[..3], d.year());
    let base = base_url();
    let c = pl_mail::templates::Ctx { base_url: &base };
    let label = import::display_label(Source::Csv, label.as_deref());
    let email = pl_mail::templates::csv_import(
        &c,
        &to,
        name.as_deref(),
        &domain,
        success,
        &label,
        &fmt(start),
        &fmt(end),
    );
    pl_mail::enqueue(pool, &email).await?;
    Ok(())
}

async fn notify_export(pool: &PgPool, args: &Value, status: &str) -> anyhow::Result<()> {
    let mut a = args.clone();
    a["status"] = status.into();
    pl_db::jobs::enqueue(
        pool,
        Enqueue::new("notify_exported_analytics", NOTIFY_EXPORT_WORKER, a).max_attempts(5),
    )
    .await?;
    Ok(())
}

fn heartbeat(pool: PgPool, id: i64) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        loop {
            tokio::time::sleep(std::time::Duration::from_secs(120)).await;
            let _ = pl_db::jobs::heartbeat(&pool, id).await;
        }
    })
}

async fn perform_import(pool: &PgPool, cfg: &IoConfig, job: Job) -> anyhow::Result<()> {
    let import_id = job.args["import_id"]
        .as_i64()
        .ok_or_else(|| anyhow::anyhow!("import job without import_id"))?;
    let row: Option<(i64, String, Date, Date)> = sqlx::query_as(
        "SELECT site_id, source, start_date, end_date FROM site_imports WHERE id = $1",
    )
    .bind(import_id)
    .fetch_optional(pool)
    .await?;
    let Some((site_id, source, start, end)) = row else {
        return Ok(()); // import was deleted meanwhile
    };
    import::set_status(pool, import_id, "importing").await?;
    let hb = heartbeat(pool.clone(), job.id);
    let res = match Source::parse(&source) {
        Some(Source::Csv) => run_csv(pool, &job, site_id, import_id, start, end).await,
        Some(Source::GoogleAnalytics4) => {
            ga4::run_import(pool, cfg, &job, site_id, import_id, start, end).await
        }
        Some(Source::Noop) => Ok(ImportOutcome::Done(None)),
        _ => Err(PermanentError(format!("unsupported import source {source}")).into()),
    };
    hb.abort();
    match res {
        Ok(ImportOutcome::Done(dates)) => {
            import::mark_complete(pool, import_id, dates).await?;
            if source == "csv" {
                import::csv_on_success(pool, site_id, import_id).await?;
            }
            if let Err(e) = notify_import(pool, import_id, true).await {
                tracing::warn!(import_id, error = %e, "import mail failed");
            }
            Ok(())
        }
        // GA4 rate limit: a resume job was scheduled; keep data and status as they are.
        Ok(ImportOutcome::Resumed) => Ok(()),
        Err(e) if e.is::<PermanentError>() || job.attempt >= job.max_attempts => {
            tracing::warn!(import_id, error = %e, "import failed");
            import::purge_import(pool, import_id).await?;
            import::set_status(pool, import_id, "failed").await?;
            if let Err(e) = notify_import(pool, import_id, false).await {
                tracing::warn!(import_id, error = %e, "import mail failed");
            }
            Ok(())
        }
        Err(e) => {
            // transient: purge what was written, let the runner retry (CE: import_fail_transient)
            import::purge_import(pool, import_id).await?;
            Err(e)
        }
    }
}

pub enum ImportOutcome {
    /// Completed; optional final (start, end) dates.
    Done(Option<(Date, Date)>),
    Resumed,
}

async fn run_csv(
    pool: &PgPool,
    job: &Job,
    site_id: i64,
    import_id: i64,
    start: Date,
    end: Date,
) -> anyhow::Result<ImportOutcome> {
    let uploads: Vec<Upload> = serde_json::from_value(job.args["uploads"].clone())
        .map_err(|e| PermanentError(format!("bad uploads: {e}")))?;
    if job.attempt <= 1 && job.args["storage"] == "local" {
        let paths: Vec<_> = uploads.iter().map(|u| u.local_path.clone()).collect();
        pl_db::jobs::enqueue(
            pool,
            Enqueue::new(
                import::IMPORT_QUEUE,
                import::CLEANER_WORKER,
                json!({"import_id": import_id, "paths": paths}),
            )
            .at(time::OffsetDateTime::now_utc() + time::Duration::hours(1)),
        )
        .await?;
    }
    import::import_csv(pool, site_id, import_id, start, end, &uploads).await?;
    Ok(ImportOutcome::Done(None))
}

async fn perform_cleanup(pool: &PgPool, job: Job) -> anyhow::Result<()> {
    let import_id = job.args["import_id"].as_i64().unwrap_or(-1);
    let busy: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM site_imports WHERE id = $1 AND status IN ('pending', 'importing'))",
    )
    .bind(import_id)
    .fetch_one(pool)
    .await?;
    if busy {
        // CE snoozes for an hour
        pl_db::jobs::enqueue(
            pool,
            Enqueue::new(
                import::IMPORT_QUEUE,
                import::CLEANER_WORKER,
                job.args.clone(),
            )
            .at(time::OffsetDateTime::now_utc() + time::Duration::hours(1)),
        )
        .await?;
        return Ok(());
    }
    if let Some(paths) = job.args["paths"].as_array() {
        for p in paths.iter().filter_map(Value::as_str) {
            let _ = std::fs::remove_file(p);
        }
    }
    Ok(())
}

/// Starts a CSV import from uploaded files (CSVs and/or a CE export zip) already saved
/// under the site's import dir. Returns (import id, (start, end), clamped?).
pub async fn start_csv_import(
    pool: &PgPool,
    cfg: &IoConfig,
    site_id: i64,
    user_id: Option<i64>,
    files: Vec<Upload>,
) -> Result<(i64, (Date, Date), bool), StartImportError> {
    let dir = import::local_dir(&cfg.data_dir, site_id);
    let mut uploads = Vec::new();
    let mut skipped = Vec::new();
    for f in files {
        if f.filename.to_ascii_lowercase().ends_with(".zip") {
            let mut u =
                import::unpack_archive(&f.local_path, &dir).map_err(StartImportError::Other)?;
            let _ = std::fs::remove_file(&f.local_path);
            uploads.append(&mut u);
        } else if names::valid_filename(&f.filename) {
            uploads.push(f);
        } else {
            // CE cancels uploads with other names and imports the rest
            let _ = std::fs::remove_file(&f.local_path);
            if !f.filename.starts_with("imported_custom_props_") {
                skipped.push(f.filename);
            }
        }
    }
    let uploads = import::dedupe_uploads(uploads);
    if uploads.is_empty() {
        return Err(match skipped.into_iter().next() {
            Some(name) => StartImportError::InvalidFilename(name),
            None => StartImportError::NoFiles,
        });
    }
    if !skipped.is_empty() {
        tracing::info!(?skipped, "skipped files with names CE would not import");
    }
    let original = names::date_range(uploads.iter().map(|u| u.filename.as_str()))
        .ok_or(StartImportError::NoFiles)?;
    let occupied = import::occupied_ranges(pool, site_id)
        .await
        .map_err(StartImportError::Other)?;
    let cutoff = import::cutoff_date(pool, site_id)
        .await
        .map_err(StartImportError::Other)?;
    let clamped = names::clamp_dates(&occupied, cutoff, original.0, original.1)
        .ok_or(StartImportError::NoTimeWindow)?;
    let args = json!({"uploads": uploads, "storage": "local"});
    let id = import::new_import(
        pool,
        site_id,
        user_id,
        Source::Csv,
        None,
        clamped.0,
        clamped.1,
        args,
    )
    .await
    .map_err(|e| match e {
        import::NewImportError::ImportInProgress => StartImportError::ImportInProgress,
        import::NewImportError::Db(e) => StartImportError::Other(e),
    })?;
    Ok((id, clamped, clamped != original))
}

#[derive(Debug)]
pub enum StartImportError {
    InvalidFilename(String),
    NoFiles,
    NoTimeWindow,
    ImportInProgress,
    Other(anyhow::Error),
}

impl StartImportError {
    /// Error code for the JSON API.
    pub fn code(&self) -> &'static str {
        match self {
            StartImportError::InvalidFilename(_) => "invalid_filename",
            StartImportError::NoFiles => "no_files",
            StartImportError::NoTimeWindow => "no_time_window",
            StartImportError::ImportInProgress => "import_in_progress",
            StartImportError::Other(_) => "internal_error",
        }
    }
}
