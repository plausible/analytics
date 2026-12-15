//! Imports: `site_imports` lifecycle (`Plausible.Imported.Importer`, `Plausible.Purge`) and
//! the CSV importer (`Plausible.Imported.CSVImporter`) writing to Postgres with `COPY`.

use std::io::BufReader;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use sqlx::{PgConnection, PgPool};
use time::Date;

use crate::csv::{Cell, TableReader};
use crate::names;
use crate::tables::{self, Table};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Source {
    Csv,
    GoogleAnalytics4,
    UniversalAnalytics,
    Noop,
}

impl Source {
    pub fn as_str(self) -> &'static str {
        match self {
            Source::Csv => "csv",
            Source::GoogleAnalytics4 => "google_analytics_4",
            Source::UniversalAnalytics => "universal_analytics",
            Source::Noop => "noop",
        }
    }
    pub fn parse(s: &str) -> Option<Self> {
        Some(match s {
            "csv" => Source::Csv,
            "google_analytics_4" => Source::GoogleAnalytics4,
            "universal_analytics" => Source::UniversalAnalytics,
            "noop" => Source::Noop,
            _ => return None,
        })
    }
    /// `label/0` of each importer.
    pub fn label(self) -> &'static str {
        match self {
            Source::Csv => "CSV",
            Source::GoogleAnalytics4 => "Google Analytics 4",
            Source::UniversalAnalytics => "Google Analytics",
            Source::Noop => "Noop",
        }
    }
}

/// `SiteImport.label/1`: "Google Analytics 4 (properties/123)".
pub fn display_label(source: Source, label: Option<&str>) -> String {
    match label {
        Some(l) => format!("{} ({l})", source.label()),
        None => source.label().to_string(),
    }
}

#[derive(Debug)]
pub enum NewImportError {
    ImportInProgress,
    Db(anyhow::Error),
}

impl std::fmt::Display for NewImportError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            NewImportError::ImportInProgress => f.write_str("import_in_progress"),
            NewImportError::Db(e) => write!(f, "{e}"),
        }
    }
}
impl std::error::Error for NewImportError {}

pub const IMPORT_WORKER: &str = "Plausible.Workers.ImportAnalytics";
pub const IMPORT_QUEUE: &str = "analytics_imports";
pub const CLEANER_WORKER: &str = "Plausible.Workers.LocalImportAnalyticsCleaner";

/// `Importer.new_import/5`: inserts a pending `site_imports` row and schedules the job in
/// one transaction. `job_args` are the importer's own args; `import_id` is added.
#[allow(clippy::too_many_arguments)]
pub async fn new_import(
    pool: &PgPool,
    site_id: i64,
    user_id: Option<i64>,
    source: Source,
    label: Option<&str>,
    start: Date,
    end: Date,
    mut job_args: serde_json::Value,
) -> Result<i64, NewImportError> {
    let db = |e: sqlx::Error| NewImportError::Db(e.into());
    let mut tx = pool.begin().await.map_err(db)?;
    // serialise concurrent new imports for the same site
    sqlx::query("SELECT pg_advisory_xact_lock(5150, $1::int)")
        .bind(site_id as i32)
        .execute(&mut *tx)
        .await
        .map_err(db)?;
    let busy: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM site_imports WHERE site_id = $1 AND status IN ('pending', 'importing'))",
    )
    .bind(site_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(db)?;
    if busy {
        return Err(NewImportError::ImportInProgress);
    }
    let id: i64 = sqlx::query_scalar(
        "INSERT INTO site_imports (site_id, imported_by_id, source, label, start_date, end_date,
                                   status, legacy, has_scroll_depth, inserted_at, updated_at)
         VALUES ($1, $2, $3, $4, $5, $6, 'pending', false, false,
                 date_trunc('second', now() AT TIME ZONE 'UTC'), date_trunc('second', now() AT TIME ZONE 'UTC'))
         RETURNING id",
    )
    .bind(site_id)
    .bind(user_id)
    .bind(source.as_str())
    .bind(label)
    .bind(start)
    .bind(end)
    .fetch_one(&mut *tx)
    .await
    .map_err(db)?;
    job_args["import_id"] = id.into();
    tx.commit().await.map_err(db)?;
    pl_db::jobs::enqueue(
        pool,
        pl_db::jobs::Enqueue::new(IMPORT_QUEUE, IMPORT_WORKER, job_args).max_attempts(3),
    )
    .await
    .map_err(NewImportError::Db)?;
    Ok(id)
}

pub async fn set_status(pool: &PgPool, import_id: i64, status: &str) -> anyhow::Result<()> {
    sqlx::query(
        "UPDATE site_imports SET status = $2, updated_at = date_trunc('second', now() AT TIME ZONE 'UTC') WHERE id = $1",
    )
    .bind(import_id)
    .bind(status)
    .execute(pool)
    .await?;
    Ok(())
}

/// `complete_changeset/2` plus `clear_stats_start_date!/1`.
pub async fn mark_complete(
    pool: &PgPool,
    import_id: i64,
    dates: Option<(Date, Date)>,
) -> anyhow::Result<()> {
    let mut tx = pool.begin().await?;
    let site_id: i64 = sqlx::query_scalar(
        "UPDATE site_imports SET status = 'completed',
                start_date = coalesce($2, start_date), end_date = coalesce($3, end_date),
                updated_at = date_trunc('second', now() AT TIME ZONE 'UTC')
         WHERE id = $1 RETURNING site_id",
    )
    .bind(import_id)
    .bind(dates.map(|d| d.0))
    .bind(dates.map(|d| d.1))
    .fetch_one(&mut *tx)
    .await?;
    sqlx::query("UPDATE sites SET stats_start_date = NULL WHERE id = $1")
        .bind(site_id)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(())
}

/// Writable Postgres table name (master stores `imported_locations` as a view over `imported_locations_raw`).
pub(crate) fn write_table_name(name: &str) -> &str {
    if name == "imported_locations" {
        "imported_locations_raw"
    } else {
        name
    }
}

/// `Plausible.Purge.delete_imported_stats!/2` for one import id.
pub async fn purge_import_data(
    conn: &mut PgConnection,
    site_id: i64,
    import_id: i64,
) -> anyhow::Result<()> {
    for t in tables::STORED {
        sqlx::query(&format!(
            "DELETE FROM {} WHERE site_id = $1 AND import_id = $2",
            write_table_name(t.name)
        ))
        .bind(site_id)
        .bind(import_id)
        .execute(&mut *conn)
        .await?;
    }
    sqlx::query("UPDATE sites SET stats_start_date = NULL WHERE id = $1")
        .bind(site_id)
        .execute(&mut *conn)
        .await?;
    Ok(())
}

/// `delete_imported_stats!(site_import)`: also purges legacy id 0 for legacy imports.
pub async fn purge_import(pool: &PgPool, import_id: i64) -> anyhow::Result<()> {
    let Some((site_id, legacy)): Option<(i64, bool)> =
        sqlx::query_as("SELECT site_id, legacy FROM site_imports WHERE id = $1")
            .bind(import_id)
            .fetch_optional(pool)
            .await?
    else {
        return Ok(());
    };
    let mut tx = pool.begin().await?;
    purge_import_data(&mut tx, site_id, import_id).await?;
    if legacy {
        purge_import_data(&mut tx, site_id, 0).await?;
    }
    tx.commit().await?;
    Ok(())
}

/// `SiteController.forget_import/2`: cancels its jobs, purges data, deletes the row.
pub async fn delete_import(pool: &PgPool, site_id: i64, import_id: i64) -> anyhow::Result<bool> {
    let exists: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM site_imports WHERE id = $1 AND site_id = $2)",
    )
    .bind(import_id)
    .bind(site_id)
    .fetch_one(pool)
    .await?;
    if !exists {
        return Ok(false);
    }
    sqlx::query(
        "UPDATE oban_jobs SET state = 'cancelled', cancelled_at = now() AT TIME ZONE 'UTC'
         WHERE queue = 'analytics_imports' AND (args ->> 'import_id')::bigint = $1
           AND state NOT IN ('completed', 'discarded', 'cancelled')",
    )
    .bind(import_id)
    .execute(pool)
    .await?;
    purge_import(pool, import_id).await?;
    sqlx::query("DELETE FROM site_imports WHERE id = $1")
        .bind(import_id)
        .execute(pool)
        .await?;
    Ok(true)
}

/// `Imported.get_occupied_date_ranges/1`.
pub async fn occupied_ranges(pool: &PgPool, site_id: i64) -> anyhow::Result<Vec<(Date, Date)>> {
    let mut v: Vec<(Date, Date)> = sqlx::query_as(
        "SELECT start_date, end_date FROM site_imports
         WHERE site_id = $1 AND status = 'completed' AND end_date - start_date >= 2
         ORDER BY inserted_at DESC",
    )
    .bind(site_id)
    .fetch_all(pool)
    .await?;
    v.sort_by_key(|r| r.0);
    Ok(v)
}

/// `Imported.get_cutoff_date/1`: first native pageview day (local) or today (local).
pub async fn cutoff_date(pool: &PgPool, site_id: i64) -> anyhow::Result<Date> {
    Ok(sqlx::query_scalar(
        "SELECT coalesce(
            (SELECT (to_timezone(min(e.timestamp), s.timezone))::date
             FROM events_v2_raw e WHERE e.site_id = s.id
               AND e.timestamp >= coalesce((to_jsonb(s) ->> 'native_stats_start_at')::timestamp, '-infinity')),
            (now() AT TIME ZONE s.timezone)::date)
         FROM sites s WHERE s.id = $1",
    )
    .bind(site_id)
    .fetch_one(pool)
    .await?)
}

/// One uploaded CSV, as in the CE job args (`{"filename", "local_path"}`).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Upload {
    pub filename: String,
    pub local_path: PathBuf,
}

/// `$DATA_DIR/plausible-imports/<site_id>`.
pub fn local_dir(data_dir: &Path, site_id: i64) -> PathBuf {
    data_dir.join("plausible-imports").join(site_id.to_string())
}

/// Unpacks an uploaded CE export archive into `dir`, keeping only importable CSVs.
pub fn unpack_archive(zip_path: &Path, dir: &Path) -> anyhow::Result<Vec<Upload>> {
    let mut f = std::fs::File::open(zip_path)?;
    let entries = crate::zip::list_entries(&mut f)?;
    std::fs::create_dir_all(dir)?;
    let mut out = Vec::new();
    for e in entries {
        let name = e.name.rsplit('/').next().unwrap_or(&e.name).to_string();
        if !names::valid_filename(&name) {
            continue; // custom props, directories, macOS metadata
        }
        let dest = dir.join(format!("{}-{}", std::process::id(), name));
        let mut w = std::fs::File::create(&dest)?;
        std::io::copy(&mut crate::zip::open_entry(&mut f, &e)?, &mut w)?;
        out.push(Upload {
            filename: name,
            local_path: dest,
        });
    }
    Ok(out)
}

/// Keeps the last valid upload per table, as the LiveView does with replaced uploads.
pub fn dedupe_uploads(uploads: Vec<Upload>) -> Vec<Upload> {
    let mut out: Vec<Upload> = Vec::new();
    for u in uploads {
        let Some((t, _, _)) = names::parse_filename(&u.filename) else {
            continue;
        };
        out.retain(|o| names::parse_filename(&o.filename).map(|p| p.0.name) != Some(t.name));
        out.push(u);
    }
    out
}

#[derive(Debug)]
pub struct PermanentError(pub String);
impl std::fmt::Display for PermanentError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}
impl std::error::Error for PermanentError {}

/// Loads the CSVs into the `imported_*` tables in one transaction, keeping rows with
/// `start <= date <= end`. Any parse error aborts the whole import (nothing is kept).
pub async fn import_csv(
    pool: &PgPool,
    site_id: i64,
    import_id: i64,
    start: Date,
    end: Date,
    uploads: &[Upload],
) -> anyhow::Result<u64> {
    let mut tx = pool.begin().await?;
    let mut rows = 0;
    for u in uploads {
        if u.filename.starts_with("imported_custom_props_") {
            continue;
        }
        let (table, _, _) = names::parse_filename(&u.filename)
            .ok_or_else(|| PermanentError(format!("invalid filename {}", u.filename)))?;
        rows += copy_file(
            &mut tx,
            table,
            site_id,
            import_id,
            start,
            end,
            &u.local_path,
        )
        .await
        .map_err(|e| match e.downcast::<std::io::Error>() {
            Ok(io) => anyhow::Error::new(PermanentError(format!("{}: {io}", u.filename))),
            Err(e) => e,
        })?;
    }
    tx.commit().await?;
    Ok(rows)
}

fn columns_sql(table: &Table) -> String {
    let mut cols = vec!["site_id", "import_id"];
    cols.extend(table.columns.iter().map(|c| c.0));
    cols.join(", ")
}

async fn copy_file(
    conn: &mut PgConnection,
    table: &'static Table,
    site_id: i64,
    import_id: i64,
    start: Date,
    end: Date,
    path: &Path,
) -> anyhow::Result<u64> {
    // Parse on a blocking thread; hand COPY-encoded chunks over a small channel so memory
    // stays at a few chunks however large the file is.
    let (tx, mut rx) = tokio::sync::mpsc::channel::<std::io::Result<Vec<u8>>>(4);
    let path = path.to_path_buf();
    let reader = tokio::task::spawn_blocking(move || -> u64 {
        let res = (|| -> std::io::Result<u64> {
            let f = std::fs::File::open(&path)?;
            let mut r = TableReader::new(BufReader::with_capacity(512 * 1024, f), table)?;
            let mut buf = Vec::with_capacity(256 * 1024);
            let mut n = 0;
            while let Some(row) = r.next_row()? {
                let Cell::Date(d) = row[0] else {
                    unreachable!()
                };
                if d < start || d > end {
                    continue;
                }
                encode_copy_row(&mut buf, site_id, import_id, &row);
                n += 1;
                if buf.len() >= 256 * 1024
                    && tx.blocking_send(Ok(std::mem::take(&mut buf))).is_err()
                {
                    return Ok(n);
                }
            }
            if !buf.is_empty() {
                let _ = tx.blocking_send(Ok(buf));
            }
            Ok(n)
        })();
        match res {
            Ok(n) => n,
            Err(e) => {
                let _ = tx.blocking_send(Err(e));
                0
            }
        }
    });
    let mut copy = conn
        .copy_in_raw(&format!(
            "COPY {} ({}) FROM STDIN",
            write_table_name(table.name),
            columns_sql(table)
        ))
        .await?;
    while let Some(chunk) = rx.recv().await {
        match chunk {
            Ok(b) => {
                copy.send(b).await?;
            }
            Err(e) => {
                let _ = copy.abort("parse error").await;
                return Err(e.into());
            }
        }
    }
    copy.finish().await?;
    Ok(reader.await?)
}

pub fn encode_copy_row(buf: &mut Vec<u8>, site_id: i64, import_id: i64, row: &[Cell]) {
    use std::io::Write;
    let _ = write!(buf, "{site_id}\t{import_id}");
    for c in row {
        buf.push(b'\t');
        match c {
            Cell::Str(s) => pl_db::copy::push_text(buf, s),
            Cell::Int(n) => {
                // bigint holds up to 2^63-1; larger counts cannot be real
                let _ = write!(buf, "{}", (*n).min(i64::MAX as u64));
            }
            Cell::Date(d) => {
                let _ = write!(
                    buf,
                    "{:04}-{:02}-{:02}",
                    d.year(),
                    u8::from(d.month()),
                    d.day()
                );
            }
        }
    }
    buf.push(b'\n');
}

/// `CSVImporter.on_success/2`: flags scroll depth when any imported page has it.
pub async fn csv_on_success(pool: &PgPool, site_id: i64, import_id: i64) -> anyhow::Result<()> {
    sqlx::query(
        "UPDATE site_imports SET has_scroll_depth = true
         WHERE id = $2 AND EXISTS (SELECT 1 FROM imported_pages
                                   WHERE site_id = $1 AND import_id = $2 AND total_scroll_depth_visits > 0)",
    )
    .bind(site_id)
    .bind(import_id)
    .execute(pool)
    .await?;
    Ok(())
}

/// Per-import pageview totals (`Stats.Clickhouse.imported_pageview_counts/1`).
pub async fn imported_pageview_counts(
    pool: &PgPool,
    site_id: i64,
) -> anyhow::Result<Vec<(i64, i64)>> {
    Ok(sqlx::query_as(
        "SELECT import_id, sum(pageviews)::bigint FROM imported_visitors WHERE site_id = $1 GROUP BY 1",
    )
    .bind(site_id)
    .fetch_all(pool)
    .await?)
}
