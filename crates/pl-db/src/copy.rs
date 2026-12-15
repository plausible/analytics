//! Zero-allocation encoding helpers for Postgres `COPY ... FROM STDIN` text format.

/// Appends `s` as a COPY text-format field, copying clean spans in bulk.
#[inline]
pub fn push_text(buf: &mut Vec<u8>, s: &str) {
    let bytes = s.as_bytes();
    let mut start = 0;
    for (i, &b) in bytes.iter().enumerate() {
        let esc: &[u8] = match b {
            b'\\' => b"\\\\",
            b'\t' => b"\\t",
            b'\n' => b"\\n",
            b'\r' => b"\\r",
            0 => b"", // Postgres text cannot hold NUL; upstream strips it too.
            _ => continue,
        };
        if i > start {
            buf.extend_from_slice(&bytes[start..i]);
        }
        buf.extend_from_slice(esc);
        start = i + 1;
    }
    if start < bytes.len() {
        buf.extend_from_slice(&bytes[start..]);
    }
}

/// Appends a nullable `text[]` column (`\N` when empty, `{"a","b"}` when non-empty)
/// directly into `buf` with zero intermediate heap allocations.
#[inline]
pub fn push_nullable_text_array<S: AsRef<str>>(buf: &mut Vec<u8>, items: &[S]) {
    if items.is_empty() {
        buf.extend_from_slice(b"\\N");
        return;
    }
    buf.push(b'{');
    for (i, it) in items.iter().enumerate() {
        if i > 0 {
            buf.push(b',');
        }
        buf.push(b'"');
        for b in it.as_ref().bytes() {
            match b {
                // Inside a Postgres array element inside COPY text format:
                // array escaping turns `\` -> `\\` and `"` -> `\"`,
                // then COPY text escaping doubles every backslash -> `\\\\` and `\\"`.
                b'\\' => buf.extend_from_slice(b"\\\\\\\\"),
                b'"' => buf.extend_from_slice(b"\\\\\""),
                b'\t' => buf.extend_from_slice(b"\\t"),
                b'\n' => buf.extend_from_slice(b"\\n"),
                b'\r' => buf.extend_from_slice(b"\\r"),
                0 => {}
                _ => buf.push(b),
            }
        }
        buf.push(b'"');
    }
    buf.push(b'}');
}

/// Appends a non-nullable `text[]` literal (used by tests / legacy callers).
pub fn push_text_array<S: AsRef<str>>(buf: &mut Vec<u8>, items: &[S]) {
    if items.is_empty() {
        buf.extend_from_slice(b"{}");
        return;
    }
    push_nullable_text_array(buf, items);
}

#[inline]
pub fn push_i64(buf: &mut Vec<u8>, mut v: i64) {
    let mut tmp = [0u8; 24];
    let neg = v < 0;
    let mut u = if neg { v.wrapping_neg() as u64 } else { v as u64 };
    let mut i = tmp.len();
    loop {
        i -= 1;
        tmp[i] = b'0' + (u % 10) as u8;
        u /= 10;
        if u == 0 {
            break;
        }
    }
    if neg {
        i -= 1;
        tmp[i] = b'-';
    }
    let _ = &mut v;
    buf.extend_from_slice(&tmp[i..]);
}

#[inline]
pub fn push_i32(buf: &mut Vec<u8>, v: i32) {
    push_i64(buf, v as i64);
}

#[inline]
pub fn push_u32(buf: &mut Vec<u8>, mut u: u32) {
    let mut tmp = [0u8; 12];
    let mut i = tmp.len();
    loop {
        i -= 1;
        tmp[i] = b'0' + (u % 10) as u8;
        u /= 10;
        if u == 0 {
            break;
        }
    }
    buf.extend_from_slice(&tmp[i..]);
}

#[inline]
pub fn push_i16(buf: &mut Vec<u8>, v: i16) {
    push_i64(buf, v as i64);
}

/// Fast stack-only formatter for UTC Unix seconds -> `YYYY-MM-DD HH:MM:SS` (19 bytes).
/// Uses Howard Hinnant's civil-from-days algorithm: zero allocations, ~10 ns.
#[inline]
pub fn push_timestamp_unix(buf: &mut Vec<u8>, unix_secs: i64) {
    let days = unix_secs.div_euclid(86_400);
    let secs_of_day = unix_secs.rem_euclid(86_400) as u32;
    let hour = (secs_of_day / 3600) as u8;
    let min = ((secs_of_day % 3600) / 60) as u8;
    let sec = (secs_of_day % 60) as u8;

    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = (z - era * 146_097) as u32;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let mut y = (yoe as i64) + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u8;
    let m = (if mp < 10 { mp + 3 } else { mp - 9 }) as u8;
    if m <= 2 {
        y += 1;
    }
    let y = y.clamp(0, 9999) as u32;

    let out: [u8; 19] = [
        b'0' + (y / 1000) as u8,
        b'0' + ((y / 100) % 10) as u8,
        b'0' + ((y / 10) % 10) as u8,
        b'0' + (y % 10) as u8,
        b'-',
        b'0' + (m / 10),
        b'0' + (m % 10),
        b'-',
        b'0' + (d / 10),
        b'0' + (d % 10),
        b' ',
        b'0' + (hour / 10),
        b'0' + (hour % 10),
        b':',
        b'0' + (min / 10),
        b'0' + (min % 10),
        b':',
        b'0' + (sec / 10),
        b'0' + (sec % 10),
    ];
    buf.extend_from_slice(&out);
}

pub fn push_display(buf: &mut Vec<u8>, v: impl std::fmt::Display) {
    use std::io::Write;
    let _ = write!(buf, "{v}");
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escapes() {
        let mut b = Vec::new();
        push_text(&mut b, "a\tb\\c\nd");
        assert_eq!(b, b"a\\tb\\\\c\\nd");
        let mut b = Vec::new();
        push_text_array(&mut b, &["x\"y", "z\\"]);
        assert_eq!(String::from_utf8(b).unwrap(), r#"{"x\\"y","z\\\\"}"#);
        let mut b = Vec::new();
        push_nullable_text_array::<&str>(&mut b, &[]);
        assert_eq!(b, b"\\N");
    }

    #[test]
    fn timestamp_format() {
        let mut b = Vec::new();
        push_timestamp_unix(&mut b, 0);
        assert_eq!(String::from_utf8(b).unwrap(), "1970-01-01 00:00:00");
        let mut b = Vec::new();
        push_timestamp_unix(&mut b, 1735689599); // 2024-12-31 23:59:59 UTC
        assert_eq!(String::from_utf8(b).unwrap(), "2024-12-31 23:59:59");
        let mut b = Vec::new();
        push_timestamp_unix(&mut b, 1765842000); // 2025-12-15 23:40:00 UTC
        assert_eq!(String::from_utf8(b).unwrap(), "2025-12-15 23:40:00");
    }
}
