//! End-to-end export → import against Postgres with upstream's own fixture data
//! (`fixtures/markosaric_com_{events,sessions}_v2_2024_04_01_2024_04_30_dump.csv`, vendored
//! from upstream's `CSVImporterTest` "export -> import" test).
//!
//! Needs `PL_TEST_DATABASE_URL` (an empty database). Skipped when it is unset.

use std::io::{BufReader, Cursor, Read};

use pl_io::csv::{Cell, RecordReader, TableReader};
use pl_io::{export, import, names, tables, zip};
use sqlx::PgPool;
use time::macros::{date, datetime};

fn env() -> Option<(String, String)> {
    Some((
        std::env::var("PL_TEST_DATABASE_URL").ok()?,
        concat!(env!("CARGO_MANIFEST_DIR"), "/../../fixtures").to_string(),
    ))
}

/// ClickHouse array literal `['a','b\'c']` → items.
fn ch_array(s: &str) -> Vec<String> {
    let inner = s.trim().trim_start_matches('[').trim_end_matches(']');
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut in_q = false;
    let mut chars = inner.chars();
    while let Some(c) = chars.next() {
        match (c, in_q) {
            ('\'', false) => in_q = true,
            ('\'', true) => {
                in_q = false;
                out.push(std::mem::take(&mut cur));
            }
            ('\\', true) => cur.extend(chars.next()),
            (c, true) => cur.push(c),
            _ => {}
        }
    }
    out
}

async fn load_dump(pool: &PgPool, path: &str, table: &str, site_id: i64) {
    let f = std::fs::File::open(path).unwrap();
    let mut r = RecordReader::new(BufReader::new(f));
    let header: Vec<String> = r
        .next_record()
        .unwrap()
        .unwrap()
        .into_iter()
        .map(|f| f.value)
        .collect();
    let col = |n: &str| header.iter().position(|h| h == n);
    let (pg_cols, kinds): (Vec<&str>, Vec<(&str, &str)>) = if table == "events" {
        let m = [
            ("timestamp", "t"),
            ("name", "t"),
            ("user_id", "u"),
            ("session_id", "u"),
            ("hostname", "t"),
            ("pathname", "t"),
            ("referrer", "t"),
            ("referrer_source", "t"),
            ("country_code", "t"),
            ("screen_size", "t"),
            ("operating_system", "t"),
            ("browser", "t"),
            ("utm_medium", "t"),
            ("utm_source", "t"),
            ("utm_campaign", "t"),
            ("meta.key", "a"),
            ("meta.value", "a"),
            ("browser_version", "t"),
            ("operating_system_version", "t"),
            ("subdivision1_code", "t"),
            ("subdivision2_code", "t"),
            ("city_geoname_id", "t"),
            ("utm_content", "t"),
            ("utm_term", "t"),
        ];
        (
            m.iter()
                .map(|(n, _)| match *n {
                    "meta.key" => "\"meta.key\"",
                    "meta.value" => "\"meta.value\"",
                    n => n,
                })
                .collect(),
            m.to_vec(),
        )
    } else {
        let m = [
            ("session_id", "u"),
            ("user_id", "u"),
            ("hostname", "t"),
            ("timestamp", "t"),
            ("start", "t"),
            ("is_bounce", "b"),
            ("entry_page", "t"),
            ("exit_page", "t"),
            ("pageviews", "t"),
            ("events", "t"),
            ("duration", "t"),
            ("referrer", "t"),
            ("referrer_source", "t"),
            ("country_code", "t"),
            ("screen_size", "t"),
            ("operating_system", "t"),
            ("browser", "t"),
            ("utm_medium", "t"),
            ("utm_source", "t"),
            ("utm_campaign", "t"),
            ("browser_version", "t"),
            ("operating_system_version", "t"),
            ("subdivision1_code", "t"),
            ("subdivision2_code", "t"),
            ("city_geoname_id", "t"),
            ("utm_content", "t"),
            ("utm_term", "t"),
            ("entry_meta.key", "a"),
            ("entry_meta.value", "a"),
            ("exit_page_hostname", "t"),
        ];
        (
            m.iter()
                .map(|(n, _)| match *n {
                    "entry_meta.key" => "\"entry_meta.key\"",
                    "entry_meta.value" => "\"entry_meta.value\"",
                    n => n,
                })
                .collect(),
            m.to_vec(),
        )
    };
    let mut buf = Vec::new();
    while let Some(rec) = r.next_record().unwrap() {
        buf.extend_from_slice(site_id.to_string().as_bytes());
        for (name, kind) in &kinds {
            buf.push(b'\t');
            let v = &rec[col(name).unwrap_or_else(|| panic!("{name}"))].value;
            match *kind {
                "u" => {
                    buf.extend_from_slice((v.parse::<u64>().unwrap() as i64).to_string().as_bytes())
                }
                "b" => buf.extend_from_slice(if v == "1" { b"1" } else { b"0" }),
                "a" => pl_db::copy::push_text_array(&mut buf, &ch_array(v)),
                _ => pl_db::copy::push_text(&mut buf, v.trim_matches('\0')),
            }
        }
        buf.push(b'\n');
    }
    let mut conn = pool.acquire().await.unwrap();
    let pg_table = match table {
        "events" => "events_v2_raw",
        "sessions" => "sessions_v2_raw",
        t => t,
    };
    let mut copy = conn
        .copy_in_raw(&format!(
            "COPY {pg_table} (site_id, {}) FROM STDIN",
            pg_cols.join(", ")
        ))
        .await
        .unwrap();
    copy.send(buf).await.unwrap();
    copy.finish().await.unwrap();
}

async fn rows_of(pool: &PgPool, t: &tables::Table, site_id: i64) -> Vec<Vec<Cell>> {
    use sqlx::Row;
    let cols: Vec<&str> = t.columns.iter().map(|c| c.0).collect();
    let sql = format!(
        "SELECT {} FROM {} WHERE site_id = $1 ORDER BY {}",
        cols.join(", "),
        t.name,
        t.columns
            .iter()
            .map(|(n, k)| format!(
                "{n}{}",
                if *k == tables::Kind::Str {
                    " COLLATE \"C\""
                } else {
                    ""
                }
            ))
            .collect::<Vec<_>>()
            .join(", ")
    );
    sqlx::query(&sql)
        .bind(site_id)
        .fetch_all(pool)
        .await
        .unwrap()
        .iter()
        .map(|r| {
            t.columns
                .iter()
                .enumerate()
                .map(|(i, (_, k))| match k {
                    tables::Kind::Date => Cell::Date(r.get(i)),
                    tables::Kind::Str => Cell::Str(r.get(i)),
                    tables::Kind::Int => Cell::Int(r.get::<i64, _>(i) as u64),
                })
                .collect()
        })
        .collect()
}

#[tokio::test]
async fn export_then_import_roundtrip() {
    let Some((db, upstream)) = env() else {
        eprintln!("skipped: set PL_TEST_DATABASE_URL");
        return;
    };
    let pool = pl_db::connect(&db, 4).await.unwrap();
    pl_db::migrate(&pool).await.unwrap();
    sqlx::query("SELECT plausible_ensure_partitions('2024-03-01', 2)")
        .execute(&pool)
        .await
        .unwrap();
    for t in ["events_v2_raw", "sessions_v2_raw", "site_imports"] {
        sqlx::query(&format!("DELETE FROM {t}"))
            .execute(&pool)
            .await
            .unwrap();
    }
    for t in tables::STORED {
        let name = if t.name == "imported_locations" {
            "imported_locations_raw"
        } else {
            t.name
        };
        sqlx::query(&format!("DELETE FROM {name}"))
            .execute(&pool)
            .await
            .unwrap();
    }
    let a = pl_db::create_site(&pool, "exported.example", "Etc/UTC", None)
        .await
        .unwrap();
    let b = pl_db::create_site(&pool, "imported.example", "Etc/UTC", None)
        .await
        .unwrap();

    load_dump(
        &pool,
        &format!("{upstream}/markosaric_com_events_v2_2024_04_01_2024_04_30_dump.csv"),
        "events",
        a.id,
    )
    .await;
    load_dump(
        &pool,
        &format!("{upstream}/markosaric_com_sessions_v2_2024_04_01_2024_04_30_dump.csv"),
        "sessions",
        a.id,
    )
    .await;

    // export
    let site = export::load_site(&pool, a.id).await.unwrap();
    let range = export::date_range(&pool, &site).await.unwrap().unwrap();
    assert_eq!(range, (date!(2024 - 04 - 01), date!(2024 - 04 - 30)));
    let opts = export::ExportOptions {
        mtime: datetime!(2024-12-31 13:45:10),
    };
    let (bytes, _) = export::write_archive(&pool, &site, range, Vec::new(), &opts)
        .await
        .unwrap();
    let (bytes2, _) = export::write_archive(&pool, &site, range, Vec::new(), &opts)
        .await
        .unwrap();
    assert_eq!(bytes, bytes2, "export must be deterministic");
    if let Ok(p) = std::env::var("PL_GOLDEN_OUT") {
        std::fs::write(p, &bytes).unwrap();
    }

    let mut cur = Cursor::new(bytes);
    let entries = zip::list_entries(&mut cur).unwrap();
    let names_in_zip: Vec<String> = entries.iter().map(|e| e.name.clone()).collect();
    let expected: Vec<String> = tables::EXPORTED
        .iter()
        .map(|t| names::entry_filename(t, range.0, range.1))
        .collect();
    assert_eq!(names_in_zip, expected);

    let read = |cur: &mut Cursor<Vec<u8>>, name: &str| {
        let e = entries.iter().find(|e| e.name.starts_with(name)).unwrap();
        let mut s = String::new();
        zip::open_entry(cur, e)
            .unwrap()
            .read_to_string(&mut s)
            .unwrap();
        s
    };
    // values asserted by upstream's own test
    let props = read(&mut cur, "imported_custom_props_");
    let lines: Vec<&str> = props.lines().collect();
    assert!(lines.contains(&r#""date","property","value","visitors","events""#));
    assert!(
        lines.contains(&r#""2024-04-01","author","Marko Saric",43,57"#),
        "{}",
        &props[..400]
    );
    assert!(lines.contains(&r#""2024-04-01","category","Posts",43,56"#));
    let pages = read(&mut cur, "imported_pages_");
    assert!(pages.starts_with(r#""date","hostname","page","visits","visitors","pageviews","total_scroll_depth","total_scroll_depth_visits","total_time_on_page","total_time_on_page_visits""#));

    // import into the second site
    let dir = std::env::temp_dir().join(format!("pl-io-golden-{}", std::process::id()));
    std::fs::create_dir_all(&dir).unwrap();
    let zip_path = dir.join("export.zip");
    std::fs::write(&zip_path, cur.get_ref()).unwrap();
    let uploads = import::dedupe_uploads(import::unpack_archive(&zip_path, &dir).unwrap());
    assert_eq!(uploads.len(), 10, "custom props are not imported");
    let (s, e) = names::date_range(uploads.iter().map(|u| u.filename.as_str())).unwrap();
    let id: i64 = sqlx::query_scalar(
        "INSERT INTO site_imports (site_id, source, start_date, end_date, status, legacy, has_scroll_depth, inserted_at, updated_at)
         VALUES ($1, 'csv', $2, $3, 'importing', false, false, now(), now()) RETURNING id",
    )
    .bind(b.id).bind(s).bind(e).fetch_one(&pool).await.unwrap();
    import::import_csv(&pool, b.id, id, s, e, &uploads)
        .await
        .unwrap();
    import::mark_complete(&pool, id, None).await.unwrap();

    let counts = import::imported_pageview_counts(&pool, b.id).await.unwrap();
    assert_eq!(
        counts,
        vec![(id, 1745)],
        "upstream expects 1745 imported pageviews"
    );

    // every imported table holds exactly the exported rows
    for t in tables::STORED {
        let csv_text = read(&mut cur, &format!("{}_2", t.name));
        let mut r = TableReader::new(csv_text.as_bytes(), t).unwrap();
        let mut from_csv = Vec::new();
        while let Some(row) = r.next_row().unwrap() {
            from_csv.push(row);
        }
        let mut sorted_csv = from_csv.clone();
        sorted_csv.sort_by(|x, y| format!("{x:?}").cmp(&format!("{y:?}")));
        let mut from_db = rows_of(&pool, t, b.id).await;
        from_db.sort_by(|x, y| format!("{x:?}").cmp(&format!("{y:?}")));
        assert_eq!(sorted_csv, from_db, "{}", t.name);
    }

    // a broken file fails the whole import and leaves nothing behind
    let bad = dir.join("bad.csv");
    std::fs::write(&bad, "\"date\",\"device\",\"visitors\",\"visit_duration\",\"bounces\"\n\"2021-12-30\",\"Desktop\",28,ehhhh....\n").unwrap();
    let good = dir.join("good.csv");
    std::fs::write(&good, "date,browser,visitors\n2021-12-30,Chrome,3\n").unwrap();
    let ups = vec![
        import::Upload {
            filename: "imported_browsers_20211230_20211231.csv".into(),
            local_path: good,
        },
        import::Upload {
            filename: "imported_devices_20211230_20211231.csv".into(),
            local_path: bad,
        },
    ];
    let err = import::import_csv(
        &pool,
        b.id,
        999,
        date!(2021 - 12 - 30),
        date!(2021 - 12 - 31),
        &ups,
    )
    .await;
    assert!(err.is_err());
    let left: i64 =
        sqlx::query_scalar("SELECT count(*) FROM imported_browsers WHERE import_id = 999")
            .fetch_one(&pool)
            .await
            .unwrap();
    assert_eq!(left, 0);
    let _ = std::fs::remove_dir_all(dir);
}
