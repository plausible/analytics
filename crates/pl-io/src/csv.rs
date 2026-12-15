//! ClickHouse `CSVWithNames`, the format of upstream's export files and CSV imports.
//!
//! Output (what ClickHouse writes): every header name, `String` and `Date` value in double
//! quotes with `"` doubled; integers bare; rows end in `\n` with no `\r`; header always present.
//!
//! Input (what ClickHouse accepts with upstream's settings): columns matched by header name in
//! any order, missing columns take defaults, unknown columns are skipped, fields quoted or
//! not, unquoted fields trimmed, empty unquoted fields take defaults, `\r\n` or `\n` line
//! ends, an optional UTF-8 BOM. A malformed value fails the whole file.

use std::io::{self, BufRead, Write};

use crate::tables::{Kind, Table};

/// Writes one header line.
pub fn write_header<W: Write>(w: &mut W, names: &[&str]) -> io::Result<()> {
    let mut line = Vec::with_capacity(names.len() * 16);
    for (i, n) in names.iter().enumerate() {
        if i > 0 {
            line.push(b',');
        }
        push_quoted(&mut line, n);
    }
    line.push(b'\n');
    w.write_all(&line)
}

/// A typed cell for output.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Cell {
    Str(String),
    Int(u64),
    /// `YYYY-MM-DD`
    Date(time::Date),
}

pub fn push_quoted(buf: &mut Vec<u8>, s: &str) {
    buf.push(b'"');
    for b in s.bytes() {
        if b == b'"' {
            buf.push(b'"');
        }
        buf.push(b);
    }
    buf.push(b'"');
}

pub fn push_date(buf: &mut Vec<u8>, d: time::Date) {
    let _ = write!(
        buf,
        "\"{:04}-{:02}-{:02}\"",
        d.year(),
        u8::from(d.month()),
        d.day()
    );
}

pub fn push_row(buf: &mut Vec<u8>, cells: &[Cell]) {
    for (i, c) in cells.iter().enumerate() {
        if i > 0 {
            buf.push(b',');
        }
        match c {
            Cell::Str(s) => push_quoted(buf, s),
            Cell::Int(n) => {
                let _ = write!(buf, "{n}");
            }
            Cell::Date(d) => push_date(buf, *d),
        }
    }
    buf.push(b'\n');
}

#[derive(Debug)]
pub struct ParseError {
    pub line: u64,
    pub msg: String,
}

impl std::fmt::Display for ParseError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "CSV line {}: {}", self.line, self.msg)
    }
}
impl std::error::Error for ParseError {}

/// Streaming RFC 4180 record reader that also accepts the ClickHouse quirks above.
pub struct RecordReader<R> {
    r: R,
    line: u64,
    started: bool,
}

/// One raw field and whether it was quoted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Field {
    pub value: String,
    pub quoted: bool,
}

impl<R: BufRead> RecordReader<R> {
    pub fn new(r: R) -> Self {
        Self {
            r,
            line: 0,
            started: false,
        }
    }

    pub fn line(&self) -> u64 {
        self.line
    }

    fn err(&self, msg: impl Into<String>) -> io::Error {
        io::Error::new(
            io::ErrorKind::InvalidData,
            ParseError {
                line: self.line,
                msg: msg.into(),
            },
        )
    }

    /// Next record, or `None` at end of input. Blank lines are skipped.
    pub fn next_record(&mut self) -> io::Result<Option<Vec<Field>>> {
        loop {
            let mut raw = Vec::new();
            if self.r.read_until(b'\n', &mut raw)? == 0 {
                return Ok(None);
            }
            self.line += 1;
            if !self.started {
                self.started = true;
                if raw.starts_with(&[0xEF, 0xBB, 0xBF]) {
                    raw.drain(..3);
                }
            }
            // A quoted field may hold newlines: keep reading while quotes are unbalanced.
            while raw.iter().filter(|&&b| b == b'"').count() % 2 == 1 {
                let n = self.r.read_until(b'\n', &mut raw)?;
                if n == 0 {
                    return Err(self.err("unterminated quoted field"));
                }
                self.line += 1;
            }
            strip_eol(&mut raw);
            if raw.iter().all(|b| *b == b' ' || *b == b'\t') {
                continue;
            }
            return self.split(&raw).map(Some);
        }
    }

    fn split(&self, raw: &[u8]) -> io::Result<Vec<Field>> {
        let mut out = Vec::new();
        let mut i = 0;
        loop {
            // leading whitespace before a field
            while i < raw.len() && (raw[i] == b' ' || raw[i] == b'\t') {
                i += 1;
            }
            if i < raw.len() && raw[i] == b'"' {
                i += 1;
                let mut v = Vec::new();
                loop {
                    if i >= raw.len() {
                        return Err(self.err("unterminated quoted field"));
                    }
                    if raw[i] == b'"' {
                        if i + 1 < raw.len() && raw[i + 1] == b'"' {
                            v.push(b'"');
                            i += 2;
                        } else {
                            i += 1;
                            break;
                        }
                    } else {
                        v.push(raw[i]);
                        i += 1;
                    }
                }
                while i < raw.len() && (raw[i] == b' ' || raw[i] == b'\t') {
                    i += 1;
                }
                out.push(Field {
                    value: String::from_utf8(v).map_err(|_| self.err("invalid UTF-8"))?,
                    quoted: true,
                });
                if i == raw.len() {
                    return Ok(out);
                }
                if raw[i] != b',' {
                    return Err(self.err("expected ',' after quoted field"));
                }
                i += 1;
            } else {
                let start = i;
                while i < raw.len() && raw[i] != b',' {
                    i += 1;
                }
                let v = std::str::from_utf8(&raw[start..i])
                    .map_err(|_| self.err("invalid UTF-8"))?
                    .trim_matches([' ', '\t'])
                    .to_string();
                out.push(Field {
                    value: v,
                    quoted: false,
                });
                if i == raw.len() {
                    return Ok(out);
                }
                i += 1;
                if i == raw.len() {
                    // trailing comma: one more empty field
                    out.push(Field {
                        value: String::new(),
                        quoted: false,
                    });
                    return Ok(out);
                }
            }
        }
    }
}

fn strip_eol(raw: &mut Vec<u8>) {
    if raw.last() == Some(&b'\n') {
        raw.pop();
        if raw.last() == Some(&b'\r') {
            raw.pop();
        }
    }
}

/// Reads a table CSV with a header, yielding rows as cells in `table.columns` order.
pub struct TableReader<R> {
    rec: RecordReader<R>,
    table: &'static Table,
    /// For each CSV column, the table column index it feeds (or `None` to skip).
    map: Vec<Option<usize>>,
    width: usize,
}

impl<R: BufRead> TableReader<R> {
    /// `width` limits the table columns used (`table.columns.len()` normally).
    pub fn new(r: R, table: &'static Table) -> io::Result<Self> {
        let mut rec = RecordReader::new(r);
        let header = rec
            .next_record()?
            .ok_or_else(|| rec.err("empty file: missing header"))?;
        let mut map = Vec::with_capacity(header.len());
        let mut seen = vec![false; table.columns.len()];
        for f in &header {
            let idx = table.columns.iter().position(|(n, _)| *n == f.value);
            if let Some(i) = idx {
                if seen[i] {
                    return Err(rec.err(format!("duplicate column {}", f.value)));
                }
                seen[i] = true;
            }
            map.push(idx);
        }
        if !seen[0] {
            return Err(rec.err("missing date column"));
        }
        Ok(Self {
            width: table.columns.len(),
            rec,
            table,
            map,
        })
    }

    pub fn next_row(&mut self) -> io::Result<Option<Vec<Cell>>> {
        let Some(fields) = self.rec.next_record()? else {
            return Ok(None);
        };
        if fields.len() != self.map.len() {
            return Err(self.rec.err(format!(
                "expected {} fields, found {}",
                self.map.len(),
                fields.len()
            )));
        }
        let mut row: Vec<Cell> = self.table.columns[..self.width]
            .iter()
            .map(|(_, k)| default_cell(*k))
            .collect();
        for (f, m) in fields.into_iter().zip(&self.map) {
            let Some(i) = *m else { continue };
            let (name, kind) = self.table.columns[i];
            if f.value.is_empty() && !f.quoted {
                continue; // input_format_csv_empty_as_default
            }
            row[i] = parse_cell(kind, &f.value)
                .map_err(|e| self.rec.err(format!("column {name}: {e}")))?;
        }
        Ok(Some(row))
    }
}

pub fn default_cell(k: Kind) -> Cell {
    match k {
        Kind::Str => Cell::Str(String::new()),
        Kind::Int => Cell::Int(0),
        Kind::Date => {
            Cell::Date(time::Date::from_calendar_date(1970, time::Month::January, 1).unwrap())
        }
    }
}

pub fn parse_cell(k: Kind, v: &str) -> Result<Cell, String> {
    match k {
        Kind::Str => Ok(Cell::Str(v.to_string())),
        Kind::Int => v
            .trim()
            .parse::<u64>()
            .map(Cell::Int)
            .map_err(|_| format!("cannot parse {v:?} as an unsigned integer")),
        Kind::Date => parse_date(v.trim())
            .map(Cell::Date)
            .ok_or_else(|| format!("cannot parse {v:?} as a date")),
    }
}

/// `YYYY-MM-DD` (ClickHouse also takes `YYYYMMDD`).
pub fn parse_date(v: &str) -> Option<time::Date> {
    let b = v.as_bytes();
    let (y, m, d) = match b.len() {
        10 if b[4] == b'-' && b[7] == b'-' => (&v[0..4], &v[5..7], &v[8..10]),
        8 if b.iter().all(u8::is_ascii_digit) => (&v[0..4], &v[4..6], &v[6..8]),
        _ => return None,
    };
    let month = time::Month::try_from(m.parse::<u8>().ok()?).ok()?;
    time::Date::from_calendar_date(y.parse().ok()?, month, d.parse().ok()?).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tables;

    fn read_all(t: &'static Table, s: &str) -> io::Result<Vec<Vec<Cell>>> {
        let mut r = TableReader::new(s.as_bytes(), t)?;
        let mut out = vec![];
        while let Some(row) = r.next_row()? {
            out.push(row);
        }
        Ok(out)
    }

    fn date(s: &str) -> Cell {
        Cell::Date(parse_date(s).unwrap())
    }

    #[test]
    fn writes_clickhouse_csv() {
        let mut buf = Vec::new();
        write_header(&mut buf, &["date", "name"]).unwrap();
        push_row(
            &mut buf,
            &[
                date("2024-04-01"),
                Cell::Str("a \"b\",c\nd".into()),
                Cell::Int(7),
            ],
        );
        assert_eq!(
            String::from_utf8(buf).unwrap(),
            "\"date\",\"name\"\n\"2024-04-01\",\"a \"\"b\"\",c\nd\",7\n"
        );
    }

    #[test]
    fn reads_quoted_and_reordered_with_missing_columns() {
        // upstream csv_importer_test: entry pages without pageviews, columns reordered
        let rows = read_all(
            &tables::ENTRY_PAGES,
            "\"date\",\"visitors\",\"entrances\",\"visit_duration\",\"bounces\",\"entry_page\"\n\
             \"2021-12-30\",1,1,0,1,\"/14776416252794997127\"\r\n",
        )
        .unwrap();
        assert_eq!(
            rows,
            vec![vec![
                date("2021-12-30"),
                Cell::Str("/14776416252794997127".into()),
                Cell::Int(1),
                Cell::Int(1),
                Cell::Int(0),
                Cell::Int(1),
                Cell::Int(0),
            ]]
        );
    }

    #[test]
    fn reads_unquoted_with_bom_and_skips_unknown_columns() {
        let rows = read_all(
            &tables::VISITORS,
            "\u{feff}date,visitors,pageviews,bounces,visits,visit_duration,extra\n2011-12-25, 5 ,50,2,7,8640,x\n\n",
        )
        .unwrap();
        assert_eq!(rows[0][0], date("2011-12-25"));
        assert_eq!(rows[0][1], Cell::Int(5));
        assert_eq!(rows[0][5], Cell::Int(8640));
    }

    #[test]
    fn multiline_quoted_value() {
        let rows = read_all(
            &tables::CUSTOM_EVENTS,
            "date,name,link_url,path,visitors,events\n2024-01-01,\"a\nb\",\"\",\"\",1,2\n",
        )
        .unwrap();
        assert_eq!(rows[0][1], Cell::Str("a\nb".into()));
    }

    #[test]
    fn rejects_garbage() {
        // upstream csv_importer_test "fails on invalid CSV"
        let e = read_all(
            &tables::DEVICES,
            "\"date\",\"device\",\"visitors\",\"visit_duration\",\"bounces\"\n\"2021-12-30\",\"Desktop\",28,ehhhh....\n",
        )
        .unwrap_err();
        assert!(e.to_string().contains("expected 5 fields"), "{e}");
        let e = read_all(&tables::DEVICES, "date,device,visitors\n2021-12-30,x,-1\n").unwrap_err();
        assert!(e.to_string().contains("visitors"), "{e}");
    }
}
