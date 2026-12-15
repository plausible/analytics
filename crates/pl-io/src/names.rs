//! File names and import date windows: ports of `Plausible.Exports.archive_filename/2`,
//! `content_disposition/1`, `CSVImporter.parse_filename!/1`, `date_range/1` and
//! `Plausible.Imported.clamp_dates/4`.

use time::Date;

use crate::tables::{self, Table};

/// `plausible.io` created on 2024-12-31 → `plausible_io_20241231.zip`.
pub fn archive_filename(domain: &str, created_on: Date) -> String {
    format!(
        "{}_{:04}{:02}{:02}.zip",
        domain.replace('.', "_"),
        created_on.year(),
        u8::from(created_on.month()),
        created_on.day()
    )
}

/// Export file name inside the archive: `imported_pages_20230101_20240312.csv`.
pub fn entry_filename(table: &Table, first: Date, last: Date) -> String {
    format!("{}_{}_{}.csv", table.name, ymd(first), ymd(last))
}

pub fn ymd(d: Date) -> String {
    format!("{:04}{:02}{:02}", d.year(), u8::from(d.month()), d.day())
}

/// Elixir `URI.encode/1`: keeps reserved and unreserved characters, escapes the rest.
fn uri_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        let keep = b.is_ascii_alphanumeric() || b"-._~:/?#[]@!$&'()*+,;=".contains(&b);
        if keep {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

pub fn content_disposition(filename: &str) -> String {
    let enc = uri_encode(filename);
    if enc == filename {
        format!("attachment; filename=\"{filename}\"")
    } else {
        format!("attachment; filename=\"plausible-export.zip\"; filename*=utf-8''{enc}")
    }
}

/// Table name and date range from an import file name. Accepts `imported_devices_…` and
/// `devices_…`. `imported_custom_props` is not importable and is rejected, as upstream.
pub fn parse_filename(filename: &str) -> Option<(&'static Table, Date, Date)> {
    let rest = filename.strip_suffix(".csv")?;
    let b = rest.as_bytes();
    if b.len() < 19 || b[b.len() - 9] != b'_' || b[b.len() - 18] != b'_' {
        return None;
    }
    let prefix = &rest[..rest.len() - 18];
    let start = parse_ymd(&rest[rest.len() - 17..rest.len() - 9])?;
    let end = parse_ymd(&rest[rest.len() - 8..])?;
    let table = tables::STORED
        .iter()
        .copied()
        .find(|t| t.name == prefix || t.name.strip_prefix("imported_") == Some(prefix))?;
    Some((table, start, end))
}

fn parse_ymd(s: &str) -> Option<Date> {
    if s.len() != 8 || !s.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    crate::csv::parse_date(s)
}

pub fn valid_filename(filename: &str) -> bool {
    parse_filename(filename).is_some()
}

/// Min start and max end over the uploads, skipping `imported_custom_props_*`.
/// `None` when nothing is left or a name is invalid.
pub fn date_range<'a>(filenames: impl IntoIterator<Item = &'a str>) -> Option<(Date, Date)> {
    let mut acc: Option<(Date, Date)> = None;
    for f in filenames {
        if f.starts_with("imported_custom_props_") {
            continue;
        }
        let (_, s, e) = parse_filename(f)?;
        acc = Some(match acc {
            None => (s, e),
            Some((ps, pe)) => (ps.min(s), pe.max(e)),
        });
    }
    acc
}

fn diff(a: Date, b: Date) -> i64 {
    (a - b).whole_days()
}

/// `Plausible.Imported.clamp_dates/4`. `occupied` must hold completed imports spanning at
/// least 2 days, sorted by start (see `get_occupied_date_ranges/1`). Ranges are inclusive.
pub fn clamp_dates(
    occupied: &[(Date, Date)],
    cutoff: Date,
    start: Date,
    end: Date,
) -> Option<(Date, Date)> {
    let end = end.min(cutoff);
    if diff(end, start) < 2 {
        return None;
    }
    let free = free_ranges((start, end), start, occupied);
    let mut best: Option<(Date, Date)> = None;
    for r in free {
        // Enum.max_by keeps the first of equal maxima
        if best.is_none_or(|b| diff(r.1, r.0) > diff(b.1, b.0)) {
            best = Some(r);
        }
    }
    best
}

fn free_ranges(import: (Date, Date), mut d: Date, occupied: &[(Date, Date)]) -> Vec<(Date, Date)> {
    let mut result = Vec::new();
    for &(first, last) in occupied {
        if diff(last, d) <= 0 {
            continue;
        }
        let in_range = first < d && last > d;
        if in_range || diff(first, d) < 2 {
            d = last;
        } else {
            result.push((d, first));
            d = last;
        }
    }
    if diff(import.1, d) >= 2 {
        result.push((d, import.1));
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use time::macros::date;

    #[test]
    fn filenames() {
        assert_eq!(
            archive_filename("plausible.io", date!(2024 - 12 - 31)),
            "plausible_io_20241231.zip"
        );
        assert_eq!(
            content_disposition("plausible_io_20241231.zip"),
            "attachment; filename=\"plausible_io_20241231.zip\""
        );
        assert_eq!(
            content_disposition("📊.zip"),
            "attachment; filename=\"plausible-export.zip\"; filename*=utf-8''%F0%9F%93%8A.zip"
        );
        assert!(parse_filename("my_data.csv").is_none());
        let (t, s, e) = parse_filename("imported_devices_00010101_20250101.csv").unwrap();
        assert_eq!(
            (t.name, s, e),
            (
                "imported_devices",
                date!(0001 - 01 - 01),
                date!(2025 - 01 - 01)
            )
        );
        assert_eq!(
            parse_filename("devices_00010101_20250101.csv")
                .unwrap()
                .0
                .name,
            "imported_devices"
        );
        assert_eq!(
            parse_filename("entry_pages_20200101_20200102.csv")
                .unwrap()
                .0
                .name,
            "imported_entry_pages"
        );
        assert!(parse_filename("imported_custom_props_20200101_20200102.csv").is_none());
        assert!(parse_filename("imported_devices_20201301_20210101.csv").is_none());
        assert_eq!(
            date_range([
                "imported_devices_20190101_20210101.csv",
                "pages_20200101_20220101.csv"
            ]),
            Some((date!(2019 - 01 - 01), date!(2022 - 01 - 01)))
        );
        assert_eq!(date_range([]), None);
    }

    // Cases from upstream test/plausible/imported_test.exs ("clamp_dates/3").
    #[test]
    fn clamp_upstream_cases() {
        let native = date!(2023 - 10 - 25);
        let far = date!(2030 - 01 - 01);
        let occ = [(date!(2016 - 04 - 03), date!(2021 - 05 - 12))];
        assert_eq!(
            clamp_dates(&occ, native, date!(2021 - 04 - 11), date!(2024 - 01 - 12)),
            Some((date!(2021 - 05 - 12), native))
        );
        let occ = [(date!(2019 - 04 - 03), date!(2021 - 05 - 12))];
        assert_eq!(
            clamp_dates(&occ, native, date!(2019 - 03 - 21), date!(2024 - 01 - 12)),
            Some((date!(2021 - 05 - 12), native))
        );
        let occ = [
            (date!(2012 - 01 - 18), date!(2018 - 03 - 09)),
            (date!(2020 - 10 - 14), date!(2024 - 04 - 01)),
        ];
        assert_eq!(
            clamp_dates(&occ, far, date!(2012 - 01 - 18), date!(2018 - 03 - 09)),
            // upstream quirk kept: the free gap after the request's end is returned
            Some((date!(2018 - 03 - 09), date!(2020 - 10 - 14)))
        );
        assert_eq!(
            clamp_dates(&[], far, date!(2021 - 05 - 12), date!(2024 - 01 - 12)),
            Some((date!(2021 - 05 - 12), date!(2024 - 01 - 12)))
        );
        assert_eq!(
            clamp_dates(&[], far, date!(2024 - 01 - 12), date!(2024 - 01 - 13)),
            None
        );
        assert_eq!(
            clamp_dates(&[], far, date!(2024 - 01 - 12), date!(2024 - 01 - 14)),
            Some((date!(2024 - 01 - 12), date!(2024 - 01 - 14)))
        );
        assert_eq!(
            clamp_dates(&[], native, date!(2023 - 10 - 28), date!(2024 - 01 - 13)),
            None
        );
    }
}
