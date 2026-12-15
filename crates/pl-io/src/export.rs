//! CSV export: port of `Plausible.Exports` on Postgres.
//!
//! Each file is the same aggregate upstream computes from `events_v2`/`sessions_v2`, with
//! these Postgres equivalents: sessions are one row, so `sum(sign * x)` is `sum(x)`;
//! `uniq()` is the exact `count(DISTINCT)`; `toDate(ts, tz)` is
//! `(ts AT TIME ZONE 'UTC' AT TIME ZONE tz)::date`; `any(hostname)` is `min(hostname)`.
//! Rows are ordered by date and then by every grouping column, so output is deterministic
//! (upstream orders by date only).

use std::io::Write;

use futures_util::TryStreamExt;
use sqlx::{PgPool, Row};
use time::Date;

use crate::csv::{self, Cell};
use crate::names;
use crate::tables::{self, Kind, Table};
use crate::zip::{DosTime, ZipWriter};

#[derive(Debug, Clone)]
pub struct ExportSite {
    pub id: i64,
    pub domain: String,
    pub timezone: String,
    /// `sites.legacy_time_on_page_cutoff`. `None` drops the two time-on-page columns.
    pub legacy_time_on_page_cutoff: Option<Date>,
}

pub async fn load_site(pool: &PgPool, site_id: i64) -> anyhow::Result<ExportSite> {
    // to_jsonb keeps this working on schemas without the cutoff column
    let row = sqlx::query(
        "SELECT domain, timezone, (to_jsonb(s) ->> 'legacy_time_on_page_cutoff')::date AS cutoff
         FROM sites s WHERE id = $1",
    )
    .bind(site_id)
    .fetch_one(pool)
    .await?;
    Ok(ExportSite {
        id: site_id,
        domain: row.try_get("domain")?,
        timezone: row.try_get("timezone")?,
        legacy_time_on_page_cutoff: row.try_get("cutoff")?,
    })
}

/// `Plausible.Exports.ensure_has_data/1`.
pub async fn has_data(pool: &PgPool, site_id: i64) -> anyhow::Result<bool> {
    Ok(
        sqlx::query_scalar("SELECT EXISTS (SELECT 1 FROM events_v2_raw WHERE site_id = $1)")
            .bind(site_id)
            .fetch_one(pool)
            .await?,
    )
}

/// First and last event date in the site's timezone; `None` without events.
pub async fn date_range(pool: &PgPool, site: &ExportSite) -> anyhow::Result<Option<(Date, Date)>> {
    let r: (Option<Date>, Option<Date>) = sqlx::query_as(
        "SELECT (to_timezone(min(timestamp), $2))::date,
                (to_timezone(max(timestamp), $2))::date
         FROM events_v2_raw WHERE site_id = $1",
    )
    .bind(site.id)
    .bind(&site.timezone)
    .fetch_one(pool)
    .await?;
    Ok(match r {
        (Some(a), Some(b)) => Some((a, b)),
        _ => None,
    })
}

/// Rows of `t` from `src` (`events` or `sessions`) for the site and date window, with the
/// local date as column `d`. Parameters: $1 site, $2 tz, $3 first date, $4 last date.
/// The UTC prefilter (±1 day around the window) lets Postgres use the partition bounds.
fn scoped(src: &str, extra_where: &str) -> String {
    format!(
        "(SELECT (x.timestamp AT TIME ZONE 'UTC' AT TIME ZONE $2)::date AS d, x.*
          FROM {src} x
          WHERE x.site_id = $1
            AND x.timestamp >= $3::date - 1 AND x.timestamp < $4::date + 2
            {extra_where}) AS t
         WHERE t.d BETWEEN $3 AND $4"
    )
}

const SESSION_METRICS_VVDBP: &str =
    "count(DISTINCT user_id), count(*), sum(duration), sum(is_bounce), sum(pageviews)";

/// SQL for one export file, ordered by every column (text in byte order), so output is
/// deterministic. Upstream orders by date only. Columns come in `table.columns` order.
pub fn ordered_query(table: &Table, with_time_on_page: bool) -> String {
    let width = if table.name == tables::PAGES.name && !with_time_on_page {
        tables::PAGES_LEGACY_COLUMNS
    } else {
        table.columns.len()
    };
    let cols: Vec<String> = (1..=width).map(|i| format!("c{i}")).collect();
    let order: Vec<String> = table.columns[..width]
        .iter()
        .zip(&cols)
        .map(|((_, k), c)| match k {
            Kind::Str => format!("{c} COLLATE \"C\""),
            _ => c.clone(),
        })
        .collect();
    format!(
        "SELECT * FROM ({}) AS q({}) ORDER BY {}",
        query_for(table, with_time_on_page),
        cols.join(", "),
        order.join(", ")
    )
}

fn query_for(table: &Table, with_time_on_page: bool) -> String {
    let s = |w: &str| scoped("sessions_v2_raw", w);
    let e = |w: &str| scoped("events_v2_raw", w);
    match table.name {
        "imported_visitors" => format!(
            "WITH s AS (SELECT d, count(DISTINCT user_id) AS visitors, sum(is_bounce) AS bounces,
                               count(*) AS visits, sum(duration) AS visit_duration
                        FROM {} GROUP BY d),
                  e AS (SELECT d, count(*) FILTER (WHERE name = 'pageview') AS pageviews
                        FROM {} GROUP BY d)
             SELECT coalesce(s.d, e.d), coalesce(s.visitors, 0), coalesce(e.pageviews, 0),
                    coalesce(s.bounces, 0), coalesce(s.visits, 0), coalesce(s.visit_duration, 0)
             FROM e FULL JOIN s ON s.d = e.d",
            s(""),
            e("")
        ),
        "imported_sources" => format!(
            "SELECT d, referrer_source, referrer, utm_source, utm_medium, utm_campaign, utm_content,
                    utm_term, sum(pageviews), count(DISTINCT user_id), count(*), sum(duration),
                    sum(is_bounce)
             FROM {}
             GROUP BY 1, 2, 3, 4, 5, 6, 7, 8",
            s("")
        ),
        "imported_pages" => {
            let tp_select = if with_time_on_page {
                ", coalesce(tp.total, 0), coalesce(tp.visits, 0)"
            } else {
                ""
            };
            let tp_join = if with_time_on_page {
                format!(
                    "LEFT JOIN (SELECT d, pathname,
                                       round(coalesce(sum(engagement_time) FILTER (WHERE timestamp >= $5), 0)::float8 / 1000)::bigint AS total,
                                       count(DISTINCT session_id) FILTER (WHERE timestamp >= $5) AS visits
                                FROM {} GROUP BY 1, 2) tp
                       ON tp.d = p.d AND tp.pathname = p.pathname",
                    e("AND x.name = 'engagement'")
                )
            } else {
                String::new()
            };
            format!(
                "SELECT p.d, p.hostname, p.pathname, p.visits, p.visitors, p.pageviews,
                        coalesce(sd.total, 0), coalesce(sd.visits, 0){tp_select}
                 FROM (SELECT d, pathname, min(hostname) AS hostname,
                              count(DISTINCT session_id) AS visits,
                              count(DISTINCT user_id) AS visitors, count(*) AS pageviews
                       FROM {base} GROUP BY 1, 2) p
                 LEFT JOIN (SELECT d, pathname, sum(m)::bigint AS total,
                                   count(DISTINCT session_id) AS visits
                            FROM (SELECT d, pathname, session_id, max(scroll_depth) AS m
                                  FROM {scroll} GROUP BY 1, 2, 3) per_session
                            GROUP BY 1, 2) sd
                   ON sd.d = p.d AND sd.pathname = p.pathname
                 {tp_join}",
                base = e("AND x.name = 'pageview'"),
                scroll = e("AND x.name = 'engagement' AND x.scroll_depth <= 100"),
            )
        }
        "imported_entry_pages" => format!(
            "SELECT d, entry_page, count(DISTINCT user_id), count(*), sum(duration),
                    sum(is_bounce), sum(pageviews)
             FROM {} GROUP BY 1, 2",
            s("")
        ),
        "imported_exit_pages" => format!(
            "SELECT d, exit_page, count(DISTINCT user_id), sum(duration), count(*),
                    sum(is_bounce), sum(pageviews)
             FROM {} GROUP BY 1, 2",
            s("")
        ),
        "imported_custom_events" => format!(
            "SELECT d, name,
                    CASE WHEN name IN ('Outbound Link: Click', 'Cloaked Link: Click', 'File Download')
                         THEN coalesce(\"meta.value\"[array_position(\"meta.key\", 'url')], '') ELSE '' END AS link_url,
                    CASE WHEN name IN ('404', 'WP Form Completions', 'Form: Submission')
                         THEN coalesce(\"meta.value\"[array_position(\"meta.key\", 'path')], '') ELSE '' END AS path,
                    count(DISTINCT user_id), count(*)
             FROM {} GROUP BY 1, 2, 3, 4",
            e("AND x.name <> 'pageview'")
        ),
        "imported_locations" => format!(
            "SELECT d, country_code, subdivision1_code, city_geoname_id::bigint, {SESSION_METRICS_VVDBP}
             FROM {} GROUP BY 1, 2, 3, 4",
            s("AND x.country_code NOT IN ('', 'ZZ')")
        ),
        "imported_devices" => format!(
            "SELECT d, screen_size, {SESSION_METRICS_VVDBP}
             FROM {} GROUP BY 1, 2",
            s("")
        ),
        "imported_browsers" => format!(
            "SELECT d, browser, browser_version, {SESSION_METRICS_VVDBP}
             FROM {} GROUP BY 1, 2, 3",
            s("")
        ),
        "imported_operating_systems" => format!(
            "SELECT d, operating_system, operating_system_version, {SESSION_METRICS_VVDBP}
             FROM {} GROUP BY 1, 2, 3",
            s("")
        ),
        "imported_custom_props" => format!(
            "SELECT t.d, p.k, p.v, count(DISTINCT t.user_id), count(*)
             FROM {}
             , LATERAL unnest(t.\"meta.key\", t.\"meta.value\") AS p(k, v)
             GROUP BY 1, 2, 3",
            // the lateral join must follow the scoped subquery, before its WHERE
            "__SCOPED__"
        )
        .replace(
            "FROM __SCOPED__\n             , LATERAL unnest(t.\"meta.key\", t.\"meta.value\") AS p(k, v)",
            &custom_props_from(),
        ),
        other => panic!("no export query for {other}"),
    }
}

fn custom_props_from() -> String {
    // `scoped()` ends with a WHERE on the local date; put the lateral join before it.
    let sc = scoped("events_v2_raw", "");
    let (from, where_) = sc.split_once(") AS t").expect("scoped shape");
    format!("FROM {from}) AS t, LATERAL unnest(t.\"meta.key\", t.\"meta.value\") AS p(k, v){where_}")
}

/// Upstream's cutoff for new time-on-page, as a naive UTC timestamp:
/// midnight of the cutoff date in the site's timezone; 1970-01-01 means 2000-01-01 UTC.
async fn time_on_page_cutoff(
    pool: &PgPool,
    site: &ExportSite,
) -> anyhow::Result<Option<time::PrimitiveDateTime>> {
    let Some(c) = site.legacy_time_on_page_cutoff else {
        return Ok(None);
    };
    if c == time::macros::date!(1970 - 01 - 01) {
        return Ok(Some(time::macros::datetime!(2000-01-01 00:00:00)));
    }
    let ts: time::PrimitiveDateTime =
        sqlx::query_scalar("SELECT ($1::date::timestamp AT TIME ZONE $2) AT TIME ZONE 'UTC'")
            .bind(c)
            .bind(&site.timezone)
            .fetch_one(pool)
            .await?;
    Ok(Some(ts))
}

pub struct ExportOptions {
    /// Zip entry timestamp. Upstream uses the server's local time when the entry starts.
    pub mtime: time::PrimitiveDateTime,
}

/// Writes the full archive for `range` into `out`. Returns the number of data rows.
pub async fn write_archive<W: Write>(
    pool: &PgPool,
    site: &ExportSite,
    range: (Date, Date),
    out: W,
    opts: &ExportOptions,
) -> anyhow::Result<(W, u64)> {
    let cutoff = time_on_page_cutoff(pool, site).await?;
    let mut zip = ZipWriter::new(out);
    let mut total = 0u64;
    let mut conn = pool.acquire().await?;
    for table in tables::EXPORTED {
        let width = if table.name == tables::PAGES.name && cutoff.is_none() {
            tables::PAGES_LEGACY_COLUMNS
        } else {
            table.columns.len()
        };
        let kinds: Vec<Kind> = table.columns[..width].iter().map(|c| c.1).collect();
        let names: Vec<&str> = table.columns[..width].iter().map(|c| c.0).collect();
        zip.start_entry(
            &names::entry_filename(table, range.0, range.1),
            DosTime::from_datetime(opts.mtime),
        )?;
        let mut buf = Vec::with_capacity(64 * 1024);
        csv::write_header(&mut buf, &names)?;
        let sql = ordered_query(table, cutoff.is_some());
        let mut q = sqlx::query(&sql)
            .bind(site.id)
            .bind(&site.timezone)
            .bind(range.0)
            .bind(range.1);
        if table.name == tables::PAGES.name {
            if let Some(c) = cutoff {
                q = q.bind(c);
            }
        }
        let mut rows = q.fetch(&mut *conn);
        let mut cells = Vec::with_capacity(width);
        while let Some(row) = rows.try_next().await? {
            cells.clear();
            for (i, k) in kinds.iter().enumerate() {
                cells.push(match k {
                    Kind::Date => Cell::Date(row.try_get(i)?),
                    Kind::Str => Cell::Str(row.try_get(i)?),
                    Kind::Int => Cell::Int(row.try_get::<i64, _>(i)?.max(0) as u64),
                });
            }
            csv::push_row(&mut buf, &cells);
            total += 1;
            if buf.len() >= 60 * 1024 {
                zip.write_data(&buf)?;
                buf.clear();
            }
        }
        drop(rows);
        zip.write_data(&buf)?;
        zip.finish_entry()?;
    }
    Ok((zip.finish()?, total))
}

/// Local storage path, as upstream: `$DATA_DIR/plausible-exports/<site_id>`.
pub fn local_export_path(data_dir: &std::path::Path, site_id: i64) -> std::path::PathBuf {
    data_dir.join("plausible-exports").join(site_id.to_string())
}

/// Runs a local export: writes to a temp file next to the target, then renames.
pub async fn export_to_local(
    pool: &PgPool,
    site_id: i64,
    data_dir: &std::path::Path,
) -> anyhow::Result<std::path::PathBuf> {
    let site = load_site(pool, site_id).await?;
    let range = date_range(pool, &site)
        .await?
        .ok_or_else(|| anyhow::anyhow!("no_data"))?;
    let path = local_export_path(data_dir, site_id);
    std::fs::create_dir_all(path.parent().unwrap())?;
    let tmp = path.with_extension(format!("tmp-{}", std::process::id()));
    let file = std::io::BufWriter::with_capacity(256 * 1024, std::fs::File::create(&tmp)?);
    let now = time::OffsetDateTime::now_utc();
    let opts = ExportOptions {
        mtime: time::PrimitiveDateTime::new(now.date(), now.time()),
    };
    let res = write_archive(pool, &site, range, file, &opts).await;
    match res {
        Ok((w, _)) => {
            w.into_inner().map_err(|e| e.into_error())?.sync_all()?;
            std::fs::rename(&tmp, &path)?;
            Ok(path)
        }
        Err(e) => {
            let _ = std::fs::remove_file(&tmp);
            Err(e)
        }
    }
}
