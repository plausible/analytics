//! Command-line access to import/export, for operators and tests.
//!
//! ```text
//! plausible-io export <site_id> <out.zip> [--mtime "2024-12-31 13:45:10"]
//! plausible-io import <site_id> <file.csv|export.zip>...   (runs the import inline)
//! plausible-io migrate-clickhouse [--site <id>]... [--force]
//! ```
//! Uses `DATABASE_URL` and, for migration, `CLICKHOUSE_DATABASE_URL`.

use std::path::PathBuf;

use pl_io::{chmigrate, export, import, names};

#[tokio::main(flavor = "current_thread")]
async fn main() -> anyhow::Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(std::env::var("RUST_LOG").unwrap_or_else(|_| "info".into()))
        .init();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let db = std::env::var("DATABASE_URL")
        .unwrap_or_else(|_| "postgres://postgres:postgres@localhost/plausible_db".into());
    match args.first().map(String::as_str) {
        Some("export") => {
            let site_id: i64 = args.get(1).ok_or_else(usage)?.parse()?;
            let out = PathBuf::from(args.get(2).ok_or_else(usage)?);
            let pool = pl_db::connect(&db, 2).await?;
            let site = export::load_site(&pool, site_id).await?;
            let range = export::date_range(&pool, &site)
                .await?
                .ok_or_else(|| anyhow::anyhow!("site {site_id} has no events"))?;
            let mtime = match flag(&args, "--mtime") {
                Some(s) => time::PrimitiveDateTime::parse(
                    &s,
                    time::macros::format_description!(
                        "[year]-[month]-[day] [hour]:[minute]:[second]"
                    ),
                )?,
                None => {
                    let n = time::OffsetDateTime::now_utc();
                    time::PrimitiveDateTime::new(n.date(), n.time())
                }
            };
            let f = std::io::BufWriter::new(std::fs::File::create(&out)?);
            let (_, rows) =
                export::write_archive(&pool, &site, range, f, &export::ExportOptions { mtime })
                    .await?;
            eprintln!(
                "wrote {} ({rows} rows, {} to {}); CE would name it {}",
                out.display(),
                range.0,
                range.1,
                names::archive_filename(&site.domain, time::OffsetDateTime::now_utc().date())
            );
        }
        Some("import") => {
            let site_id: i64 = args.get(1).ok_or_else(usage)?.parse()?;
            let files = &args[2..];
            anyhow::ensure!(!files.is_empty(), "no files given");
            let pool = pl_db::connect(&db, 2).await?;
            let tmp = std::env::temp_dir().join(format!("plausible-io-{}", std::process::id()));
            let mut uploads = Vec::new();
            for f in files {
                let p = PathBuf::from(f);
                let name = p.file_name().unwrap().to_string_lossy().to_string();
                if name.ends_with(".zip") {
                    uploads.extend(import::unpack_archive(&p, &tmp)?);
                } else {
                    uploads.push(import::Upload {
                        filename: name,
                        local_path: p,
                    });
                }
            }
            let uploads = import::dedupe_uploads(uploads);
            let range = names::date_range(uploads.iter().map(|u| u.filename.as_str()))
                .ok_or_else(|| anyhow::anyhow!("no importable CSV file names"))?;
            let occupied = import::occupied_ranges(&pool, site_id).await?;
            let cutoff = import::cutoff_date(&pool, site_id).await?;
            let (start, end) =
                names::clamp_dates(&occupied, cutoff, range.0, range.1).ok_or_else(|| {
                    anyhow::anyhow!(
                        "no_time_window: {} to {} overlaps existing data",
                        range.0,
                        range.1
                    )
                })?;
            // insert the site_imports row directly (no job) and run inline
            let id: i64 = sqlx::query_scalar(
                "INSERT INTO site_imports (site_id, source, start_date, end_date, status, legacy, has_scroll_depth, inserted_at, updated_at)
                 VALUES ($1, 'csv', $2, $3, 'importing', false, false, date_trunc('second', now() AT TIME ZONE 'UTC'), date_trunc('second', now() AT TIME ZONE 'UTC'))
                 RETURNING id",
            )
            .bind(site_id)
            .bind(start)
            .bind(end)
            .fetch_one(&pool)
            .await?;
            match import::import_csv(&pool, site_id, id, start, end, &uploads).await {
                Ok(rows) => {
                    import::mark_complete(&pool, id, None).await?;
                    import::csv_on_success(&pool, site_id, id).await?;
                    eprintln!("import {id}: {rows} rows, {start} to {end}");
                }
                Err(e) => {
                    import::set_status(&pool, id, "failed").await?;
                    return Err(e);
                }
            }
            let _ = std::fs::remove_dir_all(&tmp);
        }
        Some("migrate-clickhouse") => {
            let ch_url = std::env::var("CLICKHOUSE_DATABASE_URL")
                .map_err(|_| anyhow::anyhow!("set CLICKHOUSE_DATABASE_URL"))?;
            let ch = chmigrate::ClickHouse::new(&ch_url)?;
            let pool = pl_db::connect(&db, 2).await?;
            pl_db::migrate(&pool).await?;
            let force = args.iter().any(|a| a == "--force");
            let mut sites: Vec<i64> = args
                .windows(2)
                .filter(|w| w[0] == "--site")
                .filter_map(|w| w[1].parse().ok())
                .collect();
            if sites.is_empty() {
                sites = chmigrate::ch_site_ids(&ch).await?;
            }
            for s in sites {
                let r = chmigrate::migrate_site(&ch, &pool, s, force).await?;
                eprintln!(
                    "site {s}: {} events, {} sessions, imported {:?}",
                    r.events, r.sessions, r.imported
                );
            }
        }
        _ => return Err(usage()),
    }
    Ok(())
}

fn flag(args: &[String], name: &str) -> Option<String> {
    args.windows(2).find(|w| w[0] == name).map(|w| w[1].clone())
}

fn usage() -> anyhow::Error {
    anyhow::anyhow!(
        "usage: plausible-io export <site_id> <out.zip> [--mtime \"YYYY-MM-DD HH:MM:SS\"]\n       plausible-io import <site_id> <files>...\n       plausible-io migrate-clickhouse [--site <id>]... [--force]"
    )
}
