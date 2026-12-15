//! Streaming loader for `location_data` (countries, ISO 3166-2 subdivisions, GeoNames cities).
//!
//! Unlike the earlier Rust build, `locations.tsv.gz` is NOT embedded inside the binary
//! (saving 1.88 MB of `.rodata`) and is streamed directly in 32 KB chunks into Postgres
//! `COPY` (saving ~25 MB of startup heap spike). On upgrades or restarts where
//! `location_data_version` already matches, this returns immediately with 0 file I/O.

use std::fs::File;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

use sqlx::PgPool;

const FORMAT: &str = "3";

fn find_locations_file() -> Option<PathBuf> {
    if let Ok(dir) = std::env::var("PL_DATA_DIR") {
        let p = Path::new(&dir).join("locations.tsv.gz");
        if p.exists() {
            return Some(p);
        }
    }
    for candidate in [
        "/static/data/locations.tsv.gz",
        "crates/pl-db/data/locations.tsv.gz",
        "data/locations.tsv.gz",
    ] {
        let p = Path::new(candidate);
        if p.exists() {
            return Some(p.to_path_buf());
        }
    }
    None
}

fn loc_type_for(code: &str) -> &'static str {
    if code.bytes().all(|b| b.is_ascii_digit()) {
        "city"
    } else if code.contains('-') {
        "subdivision"
    } else {
        "country"
    }
}

/// Streams bundled location names (and optional `GEONAMES_SOURCE_FILE`) into `location_data`.
/// Skips immediately if `location_data` is already populated (e.g. from master CE or prior boot).
pub async fn seed(pool: &PgPool, geonames_source_file: Option<&str>) -> anyhow::Result<()> {
    let extra = match geonames_source_file.filter(|p| !p.trim().is_empty()) {
        Some(path) => {
            let meta = std::fs::metadata(path)?;
            let stamp = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_secs())
                .unwrap_or(0);
            Some((path.to_string(), format!("{path}:{}:{stamp}", meta.len())))
        }
        None => None,
    };

    // Fast path: if location_data is already populated by master CE (or a prior run) and no custom
    // GEONAMES_SOURCE_FILE is configured, avoid opening or decompressing the gzip file at all.
    let current: Option<(String,)> =
        sqlx::query_as("SELECT version FROM location_data_version WHERE singleton = true")
            .fetch_optional(pool)
            .await?;
    if extra.is_none() {
        if let Some((ref ver,)) = current {
            if !ver.is_empty() {
                let has_rows: bool =
                    sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM location_data LIMIT 1)")
                        .fetch_one(pool)
                        .await
                        .unwrap_or(false);
                if has_rows {
                    return Ok(());
                }
            }
        }
    }

    let Some(bundled_path) = find_locations_file() else {
        tracing::warn!("locations.tsv.gz not found; skipping location_data seed");
        return Ok(());
    };

    let file = File::open(&bundled_path)?;
    let mut reader = BufReader::with_capacity(16 * 1024, flate2::read::GzDecoder::new(file));
    let mut first = String::new();
    reader.read_line(&mut first)?;
    let bundled_version = first
        .trim_end()
        .strip_prefix("~version\t")
        .unwrap_or("unknown")
        .to_string();
    let version = match &extra {
        Some((_, stamp)) => format!("{bundled_version}/{FORMAT}+{stamp}"),
        None => format!("{bundled_version}/{FORMAT}"),
    };
    if current.as_ref().is_some_and(|(v,)| v == &version) {
        return Ok(());
    }

    let started = std::time::Instant::now();
    let mut tx = pool.begin().await?;
    sqlx::query(
        "CREATE TEMP TABLE location_data_seed (type text, id text, name text) ON COMMIT DROP",
    )
    .execute(&mut *tx)
    .await?;
    let mut copy = tx
        .copy_in_raw("COPY location_data_seed (type, id, name) FROM STDIN")
        .await?;

    let mut chunk = Vec::<u8>::with_capacity(32 * 1024);
    let mut line = String::with_capacity(256);
    loop {
        line.clear();
        if reader.read_line(&mut line)? == 0 {
            break;
        }
        let trimmed = line.trim_end_matches(['\r', '\n']);
        let mut f = trimmed.split('\t');
        if let (Some(code), Some(name)) = (f.next(), f.next()) {
            push_row(&mut chunk, loc_type_for(code), code, name);
            if chunk.len() >= 32 * 1024 {
                copy.send(chunk.as_slice()).await?;
                chunk.clear();
            }
        }
    }
    drop(reader);

    if let Some((path, _)) = &extra {
        let mut r = BufReader::with_capacity(16 * 1024, File::open(path)?);
        loop {
            line.clear();
            if r.read_line(&mut line)? == 0 {
                break;
            }
            let trimmed = line.trim_end_matches(['\r', '\n']);
            let mut parts = trimmed.split('\t');
            if let (Some(id), Some(name)) = (parts.next(), parts.next()) {
                let id = id.trim();
                if !id.is_empty() && id.bytes().all(|b| b.is_ascii_digit()) {
                    push_row(&mut chunk, "city", id, name);
                    if chunk.len() >= 32 * 1024 {
                        copy.send(chunk.as_slice()).await?;
                        chunk.clear();
                    }
                }
            }
        }
    }

    if !chunk.is_empty() {
        copy.send(chunk.as_slice()).await?;
        chunk.clear();
    }
    drop(chunk);
    let rows = copy.finish().await?;

    sqlx::query(
        "INSERT INTO location_data (type, id, name)
         SELECT DISTINCT ON (type, id) type, id, name FROM location_data_seed ORDER BY type, id
         ON CONFLICT (type, id) DO UPDATE SET name = EXCLUDED.name
         WHERE location_data.name <> EXCLUDED.name",
    )
    .execute(&mut *tx)
    .await?;
    sqlx::query(
        "INSERT INTO location_data_version (singleton, version) VALUES (true, $1)
         ON CONFLICT (singleton) DO UPDATE SET version = EXCLUDED.version",
    )
    .bind(&version)
    .execute(&mut *tx)
    .await?;
    tx.commit().await?;
    tracing::info!(
        rows,
        %version,
        ms = started.elapsed().as_millis() as u64,
        "location_data loaded (streaming)"
    );
    Ok(())
}

fn push_row(buf: &mut Vec<u8>, loc_type: &str, id: &str, name: &str) {
    let name = name.trim();
    if id.is_empty() || name.is_empty() {
        return;
    }
    buf.extend_from_slice(loc_type.as_bytes());
    buf.push(b'\t');
    push_clean(buf, id);
    buf.push(b'\t');
    push_clean(buf, name);
    buf.push(b'\n');
}

fn push_clean(buf: &mut Vec<u8>, s: &str) {
    for b in s.bytes() {
        match b {
            b'\\' => buf.extend_from_slice(b"\\\\"),
            b'\t' | b'\n' | b'\r' => buf.push(b' '),
            0 => {}
            _ => buf.push(b),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bundled_names_streaming() {
        let p = Path::new(concat!(env!("CARGO_MANIFEST_DIR"), "/data/locations.tsv.gz"));
        let mut r = BufReader::new(flate2::read::GzDecoder::new(File::open(p).unwrap()));
        let mut found = std::collections::HashMap::new();
        let targets = ["5128581", "1735161", "IN-WB", "GB-ENG", "XK"];
        let mut line = String::new();
        while r.read_line(&mut line).unwrap() > 0 {
            let trimmed = line.trim_end_matches(['\r', '\n']);
            if let Some((code, rest)) = trimmed.split_once('\t') {
                if targets.contains(&code) {
                    let name = rest.split('\t').next().unwrap();
                    found.insert(code.to_string(), (loc_type_for(code), name.to_string()));
                }
            }
            line.clear();
        }
        assert_eq!(found["5128581"], ("city", "New York City".into()));
        assert_eq!(found["1735161"], ("city", "Kuala Lumpur".into()));
        assert_eq!(found["IN-WB"], ("subdivision", "West Bengal".into()));
        assert_eq!(found["GB-ENG"], ("subdivision", "England".into()));
        assert_eq!(found["XK"], ("country", "Kosovo".into()));
    }
}
