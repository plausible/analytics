//! One-time data migration from a CE install's ClickHouse to this server's Postgres.
//!
//! CE keeps config (users, sites, site_imports, …) in Postgres, which this server adopts as
//! is; only the analytics data lives in ClickHouse. This copies, per site:
//! `events_v2` → `events`, `sessions_v2` (collapsed with `FINAL`, `sign = 1`) → `sessions`,
//! and the ten `imported_*` tables. Rows stream over ClickHouse's HTTP interface as
//! `TabSeparated` and go into Postgres with `COPY`, so memory stays flat.
//!
//! Conversions: `UInt64` ids keep their bits as `bigint`; `country_code` `\0\0` becomes `''`;
//! `meta.key`/`meta.value` become `text[]`; `is_bounce` becomes boolean.

use futures_util::StreamExt;
use reqwest::Url;
use sqlx::PgPool;

use crate::tables;

pub struct ClickHouse {
    url: Url,
    database: String,
    client: reqwest::Client,
}

impl ClickHouse {
    /// CE's `CLICKHOUSE_DATABASE_URL`, e.g. `http://user:pass@plausible_events_db:8123/plausible_events_db`.
    pub fn new(database_url: &str) -> anyhow::Result<Self> {
        let mut url = Url::parse(database_url)?;
        let database = url.path().trim_matches('/').to_string();
        let database = if database.is_empty() {
            "default".into()
        } else {
            database
        };
        url.set_path("/");
        Ok(Self {
            url,
            database,
            client: reqwest::Client::new(),
        })
    }

    async fn request(&self, sql: &str) -> anyhow::Result<reqwest::Response> {
        let mut u = self.url.clone();
        let (user, pass) = (u.username().to_string(), u.password().map(str::to_string));
        let _ = u.set_username("");
        let _ = u.set_password(None);
        u.query_pairs_mut().append_pair("database", &self.database);
        let mut req = self.client.post(u).body(sql.to_string());
        if !user.is_empty() {
            req = req.basic_auth(user, pass);
        }
        let resp = req.send().await?;
        if !resp.status().is_success() {
            let s = resp.status();
            anyhow::bail!("ClickHouse {s}: {}", resp.text().await.unwrap_or_default());
        }
        Ok(resp)
    }

    pub async fn scalar(&self, sql: &str) -> anyhow::Result<String> {
        Ok(self
            .request(&format!("{sql} FORMAT TabSeparated"))
            .await?
            .text()
            .await?
            .trim()
            .to_string())
    }

    pub async fn columns(&self, table: &str) -> anyhow::Result<Vec<String>> {
        let s = self
            .scalar(&format!(
                "SELECT name FROM system.columns WHERE database = currentDatabase() AND table = '{table}' ORDER BY position"
            ))
            .await?;
        Ok(s.lines().map(str::to_string).collect())
    }
}

/// Unescapes one ClickHouse TabSeparated field. `None` is `\N` (NULL).
pub fn unescape_tsv(f: &[u8]) -> Option<Vec<u8>> {
    if f == b"\\N" {
        return None;
    }
    let mut out = Vec::with_capacity(f.len());
    let mut i = 0;
    while i < f.len() {
        if f[i] == b'\\' && i + 1 < f.len() {
            out.push(match f[i + 1] {
                b'n' => b'\n',
                b't' => b'\t',
                b'r' => b'\r',
                b'b' => 8,
                b'f' => 12,
                b'0' => 0,
                b'a' => 7,
                b'v' => 11,
                c => c, // \\ \' and anything else
            });
            i += 2;
        } else {
            out.push(f[i]);
            i += 1;
        }
    }
    Some(out)
}

/// How each selected column becomes a Postgres COPY text field.
#[derive(Clone, Copy)]
enum Conv {
    Text,
    /// UInt64 bits as bigint
    U64AsI64,
    /// FixedString(2) country with `\0\0` for unknown
    Country,
    /// JSON array (from `toJSONString`) as `text[]`
    JsonArray,
    /// UInt8 0/1 as boolean
    Bool,
}

fn convert(c: Conv, raw: Option<Vec<u8>>, buf: &mut Vec<u8>) -> anyhow::Result<()> {
    let Some(v) = raw else {
        buf.extend_from_slice(b"\\N");
        return Ok(());
    };
    let s = String::from_utf8_lossy(&v);
    match c {
        Conv::Text => pl_db::copy::push_text(buf, &s),
        Conv::U64AsI64 => {
            let n: u64 = s.parse()?;
            pl_db::copy::push_display(buf, n as i64);
        }
        Conv::Country => {
            let t = s.trim_matches('\0');
            pl_db::copy::push_text(buf, t);
        }
        Conv::JsonArray => {
            let items: Vec<String> = serde_json::from_str(&s)?;
            pl_db::copy::push_text_array(buf, &items);
        }
        Conv::Bool => buf.extend_from_slice(if s == "1" { b"t" } else { b"f" }),
    }
    Ok(())
}

/// (ClickHouse expression, Postgres column, conversion)
type Col = (&'static str, &'static str, Conv);

const EVENT_COLS: &[Col] = &[
    ("site_id", "site_id", Conv::Text),
    ("timestamp", "timestamp", Conv::Text),
    ("name", "name", Conv::Text),
    ("hostname", "hostname", Conv::Text),
    ("pathname", "pathname", Conv::Text),
    ("user_id", "user_id", Conv::U64AsI64),
    ("session_id", "session_id", Conv::U64AsI64),
    ("referrer", "referrer", Conv::Text),
    ("referrer_source", "referrer_source", Conv::Text),
    ("click_id_param", "click_id_param", Conv::Text),
    ("utm_medium", "utm_medium", Conv::Text),
    ("utm_source", "utm_source", Conv::Text),
    ("utm_campaign", "utm_campaign", Conv::Text),
    ("utm_content", "utm_content", Conv::Text),
    ("utm_term", "utm_term", Conv::Text),
    ("country_code", "country_code", Conv::Country),
    ("subdivision1_code", "subdivision1_code", Conv::Text),
    ("subdivision2_code", "subdivision2_code", Conv::Text),
    ("city_geoname_id", "city_geoname_id", Conv::Text),
    ("screen_size", "screen_size", Conv::Text),
    ("operating_system", "operating_system", Conv::Text),
    (
        "operating_system_version",
        "operating_system_version",
        Conv::Text,
    ),
    ("browser", "browser", Conv::Text),
    ("browser_version", "browser_version", Conv::Text),
    ("toJSONString(`meta.key`)", "\"meta.key\"", Conv::JsonArray),
    ("toJSONString(`meta.value`)", "\"meta.value\"", Conv::JsonArray),
    ("scroll_depth", "scroll_depth", Conv::Text),
    ("engagement_time", "engagement_time", Conv::Text),
];

const SESSION_COLS: &[Col] = &[
    ("site_id", "site_id", Conv::Text),
    ("session_id", "session_id", Conv::U64AsI64),
    ("user_id", "user_id", Conv::U64AsI64),
    ("hostname", "hostname", Conv::Text),
    ("start", "start", Conv::Text),
    ("timestamp", "timestamp", Conv::Text),
    ("duration", "duration", Conv::Text),
    ("is_bounce", "is_bounce", Conv::Text),
    ("entry_page", "entry_page", Conv::Text),
    ("exit_page", "exit_page", Conv::Text),
    ("exit_page_hostname", "exit_page_hostname", Conv::Text),
    ("pageviews", "pageviews", Conv::Text),
    ("events", "events", Conv::Text),
    (
        "toJSONString(`entry_meta.key`)",
        "\"entry_meta.key\"",
        Conv::JsonArray,
    ),
    (
        "toJSONString(`entry_meta.value`)",
        "\"entry_meta.value\"",
        Conv::JsonArray,
    ),
    ("referrer", "referrer", Conv::Text),
    ("referrer_source", "referrer_source", Conv::Text),
    ("click_id_param", "click_id_param", Conv::Text),
    ("utm_medium", "utm_medium", Conv::Text),
    ("utm_source", "utm_source", Conv::Text),
    ("utm_campaign", "utm_campaign", Conv::Text),
    ("utm_content", "utm_content", Conv::Text),
    ("utm_term", "utm_term", Conv::Text),
    ("country_code", "country_code", Conv::Country),
    ("subdivision1_code", "subdivision1_code", Conv::Text),
    ("subdivision2_code", "subdivision2_code", Conv::Text),
    ("city_geoname_id", "city_geoname_id", Conv::Text),
    ("screen_size", "screen_size", Conv::Text),
    ("operating_system", "operating_system", Conv::Text),
    (
        "operating_system_version",
        "operating_system_version",
        Conv::Text,
    ),
    ("browser", "browser", Conv::Text),
    ("browser_version", "browser_version", Conv::Text),
];

/// Streams `SELECT <cols> FROM <from>` into `COPY <pg_table>`; returns rows copied.
async fn stream_copy(
    ch: &ClickHouse,
    pool: &PgPool,
    cols: &[Col],
    from: &str,
    pg_table: &str,
) -> anyhow::Result<u64> {
    let select: Vec<&str> = cols.iter().map(|c| c.0).collect();
    let pg_cols: Vec<&str> = cols.iter().map(|c| c.1).collect();
    let sql = format!(
        "SELECT {} FROM {from} FORMAT TabSeparated",
        select.join(", ")
    );
    let resp = ch.request(&sql).await?;
    let mut conn = pool.acquire().await?;
    let mut copy = conn
        .copy_in_raw(&format!(
            "COPY {pg_table} ({}) FROM STDIN",
            pg_cols.join(", ")
        ))
        .await?;
    let mut stream = resp.bytes_stream();
    let mut pending: Vec<u8> = Vec::new();
    let mut out = Vec::with_capacity(1 << 20);
    let mut rows = 0u64;
    let handle_line = |line: &[u8], out: &mut Vec<u8>| -> anyhow::Result<()> {
        let fields: Vec<&[u8]> = line.split(|b| *b == b'\t').collect();
        anyhow::ensure!(
            fields.len() == cols.len(),
            "ClickHouse row has {} fields, expected {}",
            fields.len(),
            cols.len()
        );
        for (i, (f, c)) in fields.iter().zip(cols).enumerate() {
            if i > 0 {
                out.push(b'\t');
            }
            convert(c.2, unescape_tsv(f), out)?;
        }
        out.push(b'\n');
        Ok(())
    };
    while let Some(chunk) = stream.next().await {
        pending.extend_from_slice(&chunk?);
        let mut start = 0;
        while let Some(nl) = pending[start..].iter().position(|b| *b == b'\n') {
            handle_line(&pending[start..start + nl], &mut out)?;
            rows += 1;
            start += nl + 1;
        }
        pending.drain(..start);
        if out.len() >= 1 << 20 {
            copy.send(std::mem::take(&mut out)).await?;
        }
    }
    if !pending.is_empty() {
        handle_line(&pending, &mut out)?;
        rows += 1;
    }
    if !out.is_empty() {
        copy.send(out).await?;
    }
    copy.finish().await?;
    Ok(rows)
}

#[derive(Debug, Default)]
pub struct Report {
    pub events: u64,
    pub sessions: u64,
    pub imported: Vec<(&'static str, u64)>,
}

/// Migrates one site. Refuses when Postgres already holds events for it, unless `force`
/// (then existing native and imported rows of the site are replaced).
pub async fn migrate_site(
    ch: &ClickHouse,
    pool: &PgPool,
    site_id: i64,
    force: bool,
) -> anyhow::Result<Report> {
    let has: bool = sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM events_v2_raw WHERE site_id = $1) OR EXISTS (SELECT 1 FROM sessions_v2_raw WHERE site_id = $1)",
    )
    .bind(site_id)
    .fetch_one(pool)
    .await?;
    if has && !force {
        anyhow::bail!(
            "site {site_id} already has events in Postgres; pass --force to replace them"
        );
    }
    if has {
        sqlx::query("DELETE FROM events_v2_raw WHERE site_id = $1")
            .bind(site_id)
            .execute(pool)
            .await?;
        sqlx::query("DELETE FROM sessions_v2_raw WHERE site_id = $1")
            .bind(site_id)
            .execute(pool)
            .await?;
    }
    for t in tables::STORED {
        sqlx::query(&format!(
            "DELETE FROM {} WHERE site_id = $1",
            crate::import::write_table_name(t.name)
        ))
        .bind(site_id)
        .execute(pool)
        .await?;
    }

    // partitions from the first month of data
    let min = ch
        .scalar(&format!(
            "SELECT toString(toDate(least(
                (SELECT min(timestamp) FROM events_v2 WHERE site_id = {site_id}),
                (SELECT min(start) FROM sessions_v2 WHERE site_id = {site_id}))))"
        ))
        .await?;
    if let Some(d) = crate::csv::parse_date(&min) {
        if d.year() > 1970 {
            sqlx::query("SELECT plausible_ensure_partitions($1, 2)")
                .bind(d)
                .execute(pool)
                .await?;
        }
    }

    let mut report = Report {
        events: 0,
        sessions: 0,
        imported: Vec::new(),
    };
    report.events = stream_copy(
        ch,
        pool,
        EVENT_COLS,
        &format!("events_v2 WHERE site_id = {site_id}"),
        "events_v2_raw",
    )
    .await?;

    // FINAL collapses the VersionedCollapsingMergeTree sign pairs; a session id seen with
    // two start times stays two rows, matching the (site_id, session_id, start) key.
    let tmp = format!("pl_ch_sessions_{site_id}");
    sqlx::query(&format!("DROP TABLE IF EXISTS {tmp}"))
        .execute(pool)
        .await?;
    sqlx::query(&format!(
        "CREATE UNLOGGED TABLE {tmp} (LIKE sessions_v2_raw INCLUDING DEFAULTS)"
    ))
    .execute(pool)
    .await?;
    let copied = stream_copy(
        ch,
        pool,
        SESSION_COLS,
        &format!("sessions_v2 FINAL WHERE site_id = {site_id} AND sign = 1"),
        &tmp,
    )
    .await;
    let copied = match copied {
        Ok(n) => n,
        Err(e) => {
            let _ = sqlx::query(&format!("DROP TABLE IF EXISTS {tmp}"))
                .execute(pool)
                .await;
            return Err(e);
        }
    };
    let inserted = sqlx::query(&format!(
        "INSERT INTO sessions_v2_raw SELECT * FROM {tmp} ON CONFLICT (site_id, session_id, start) DO NOTHING"
    ))
    .execute(pool)
    .await?
    .rows_affected();
    sqlx::query(&format!("DROP TABLE {tmp}"))
        .execute(pool)
        .await?;
    if inserted != copied {
        tracing::warn!(site_id, copied, inserted, "duplicate session keys skipped");
    }
    report.sessions = inserted;

    for t in tables::STORED {
        let ch_cols = ch.columns(t.name).await?;
        let mut cols: Vec<Col> = vec![
            ("site_id", "site_id", Conv::Text),
            ("import_id", "import_id", Conv::Text),
        ];
        for (name, _) in t.columns.iter().chain(
            tables::extra_stored_columns(t)
                .iter()
                .map(|n| (*n, tables::Kind::Str))
                .collect::<Vec<_>>()
                .iter(),
        ) {
            // older CE schemas may lack newer columns: those keep their Postgres default
            if ch_cols.iter().any(|c| c == name) {
                let leaked: &'static str = Box::leak(name.to_string().into_boxed_str());
                cols.push((leaked, leaked, Conv::Text));
            }
        }
        let n = stream_copy(
            ch,
            pool,
            &cols,
            &format!("{} WHERE site_id = {site_id}", t.name),
            t.name,
        )
        .await?;
        report.imported.push((t.name, n));
    }
    Ok(report)
}

/// Site ids present in ClickHouse.
pub async fn ch_site_ids(ch: &ClickHouse) -> anyhow::Result<Vec<i64>> {
    let s = ch
        .scalar("SELECT DISTINCT site_id FROM (SELECT site_id FROM events_v2 UNION ALL SELECT site_id FROM imported_visitors) ORDER BY site_id")
        .await?;
    Ok(s.lines().filter_map(|l| l.parse().ok()).collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tsv_conversions() {
        assert_eq!(unescape_tsv(b"\\N"), None);
        assert_eq!(unescape_tsv(b"a\\tb\\\\c\\'d").unwrap(), b"a\tb\\c'd");
        let mut b = Vec::new();
        convert(Conv::Country, unescape_tsv(b"\\0\\0"), &mut b).unwrap();
        assert!(b.is_empty());
        convert(
            Conv::U64AsI64,
            Some(b"18446744073709551615".to_vec()),
            &mut b,
        )
        .unwrap();
        assert_eq!(b, b"-1");
        let mut b = Vec::new();
        convert(
            Conv::JsonArray,
            Some(br#"["author","url"]"#.to_vec()),
            &mut b,
        )
        .unwrap();
        assert_eq!(b, br#"{"author","url"}"#);
    }
}
