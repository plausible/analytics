//! GeoIP database setup, with the same variables as Plausible CE:
//! - `MAXMIND_LICENSE_KEY` (+ `MAXMIND_EDITION`, default `GeoLite2-City`): download from
//!   MaxMind into `PERSISTENT_CACHE_DIR` and refresh weekly.
//! - `IP_GEOLOCATION_DB`: path to a `.mmdb` or `.mmdb.gz` file (MaxMind or DB-IP).
//! - neither: the DB-IP country database bundled in the Docker image, if present.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use pl_ingest::geo::Geo;

use crate::config::Config;

const BUNDLED_DB: &str = "/geo/dbip-country.mmdb";
const REFRESH_AFTER: Duration = Duration::from_secs(7 * 24 * 3600);

/// `PERSISTENT_CACHE_DIR` if we can write to it, else a temp directory (re-downloaded on
/// restart). Platforms such as bunny.net Magic Containers mount volumes we may not own.
fn cache_dir(cfg: &Config) -> PathBuf {
    let preferred = &cfg.persistent_cache_dir;
    let probe = preferred.join(".write-test");
    if std::fs::create_dir_all(preferred).is_ok() && std::fs::write(&probe, b"").is_ok() {
        let _ = std::fs::remove_file(probe);
        return preferred.clone();
    }
    let fallback = std::env::temp_dir().join("plausible");
    let _ = std::fs::create_dir_all(&fallback);
    tracing::warn!(dir = %preferred.display(), fallback = %fallback.display(), "cache dir not writable");
    fallback
}

pub fn start(cfg: &Config, geo: Geo) {
    if let Some(key) = cfg.maxmind_license_key.clone() {
        let path = cache_dir(cfg).join(format!("{}.mmdb", cfg.maxmind_edition));
        if path.exists() {
            load(&geo, &path);
        }
        let edition = cfg.maxmind_edition.clone();
        tokio::spawn(async move {
            loop {
                if is_stale(&path) {
                    match download_maxmind(&key, &edition, &path).await {
                        Ok(()) => load(&geo, &path),
                        Err(e) => tracing::warn!(error = %e, edition, "MaxMind download failed"),
                    }
                }
                tokio::time::sleep(Duration::from_secs(24 * 3600)).await;
            }
        });
    } else if let Some(p) = cfg.ip_geolocation_db.as_deref() {
        let p = PathBuf::from(p);
        if p.extension().is_some_and(|e| e == "gz") {
            let out = cache_dir(cfg).join(
                p.file_stem()
                    .map(PathBuf::from)
                    .unwrap_or_else(|| "geo.mmdb".into()),
            );
            match gunzip(&p, &out) {
                Ok(()) => load(&geo, &out),
                Err(e) => tracing::warn!(error = %e, "could not decompress IP_GEOLOCATION_DB"),
            }
        } else {
            load(&geo, &p);
        }
    } else if Path::new(BUNDLED_DB).exists() {
        load(&geo, Path::new(BUNDLED_DB));
    } else {
        tracing::info!(
            "no GeoIP database configured; set MAXMIND_LICENSE_KEY or IP_GEOLOCATION_DB"
        );
    }
}

fn load(geo: &Geo, path: &Path) {
    match geo.load(path) {
        Ok(()) => tracing::info!(path = %path.display(), "GeoIP database loaded"),
        Err(e) => tracing::warn!(error = %e, "GeoIP database could not be loaded"),
    }
}

fn is_stale(path: &Path) -> bool {
    std::fs::metadata(path)
        .and_then(|m| m.modified())
        .map(|t| SystemTime::now().duration_since(t).unwrap_or_default() > REFRESH_AFTER)
        .unwrap_or(true)
}

fn gunzip(src: &Path, dst: &Path) -> std::io::Result<()> {
    let tmp = dst.with_extension("mmdb.tmp");
    let mut dec = flate2::read::GzDecoder::new(std::fs::File::open(src)?);
    let mut out = std::fs::File::create(&tmp)?;
    std::io::copy(&mut dec, &mut out)?;
    out.flush()?;
    std::fs::rename(tmp, dst)
}

async fn download_maxmind(key: &str, edition: &str, dst: &Path) -> anyhow::Result<()> {
    use futures_util::StreamExt;
    tracing::info!(edition, "downloading MaxMind database");
    let url = reqwest::Url::parse_with_params(
        "https://download.maxmind.com/app/geoip_download",
        &[
            ("edition_id", edition),
            ("license_key", key),
            ("suffix", "tar.gz"),
        ],
    )?;
    let resp = reqwest::Client::builder()
        .timeout(Duration::from_secs(300))
        .build()?
        .get(url)
        .send()
        .await?;
    if !resp.status().is_success() {
        // The URL carries the key, so report only the status.
        anyhow::bail!("MaxMind answered HTTP {}", resp.status());
    }
    if let Some(dir) = dst.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let archive = dst.with_extension("tar.gz.tmp");
    let mut file = std::fs::File::create(&archive)?;
    let mut body = resp.bytes_stream();
    while let Some(chunk) = body.next().await {
        file.write_all(&chunk?)?;
    }
    file.flush()?;
    drop(file);
    let (archive2, dst2) = (archive.clone(), dst.to_path_buf());
    tokio::task::spawn_blocking(move || extract_mmdb(&archive2, &dst2)).await??;
    let _ = std::fs::remove_file(archive);
    Ok(())
}

/// Extracts the single `*.mmdb` from MaxMind's tarball and renames it over `dst` atomically.
fn extract_mmdb(archive: &Path, dst: &Path) -> anyhow::Result<()> {
    let tmp = dst.with_extension("mmdb.tmp");
    let mut ar = tar::Archive::new(flate2::read::GzDecoder::new(std::fs::File::open(archive)?));
    for entry in ar.entries()? {
        let mut entry = entry?;
        if entry.path()?.extension().is_some_and(|e| e == "mmdb") {
            let mut out = std::fs::File::create(&tmp)?;
            std::io::copy(&mut entry, &mut out)?;
            out.flush()?;
            std::fs::rename(&tmp, dst)?;
            return Ok(());
        }
    }
    anyhow::bail!("no .mmdb file in MaxMind archive")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_mmdb_from_maxmind_style_tarball() {
        let src = Path::new(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../fixtures/GeoLite2-City-Test.mmdb"
        ));
        let dir = std::env::temp_dir().join(format!("plrs-geo-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let archive = dir.join("db.tar.gz");
        {
            let gz = flate2::write::GzEncoder::new(
                std::fs::File::create(&archive).unwrap(),
                flate2::Compression::fast(),
            );
            let mut b = tar::Builder::new(gz);
            b.append_path_with_name(src, "GeoLite2-City_20261208/GeoLite2-City.mmdb")
                .unwrap();
            b.into_inner().unwrap().finish().unwrap();
        }
        let dst = dir.join("GeoLite2-City.mmdb");
        extract_mmdb(&archive, &dst).unwrap();
        let geo = Geo::default();
        geo.load(&dst).unwrap();
        assert_eq!(geo.lookup("2.125.160.216").unwrap().country_code, "GB");
        std::fs::remove_dir_all(dir).unwrap();
    }
}
