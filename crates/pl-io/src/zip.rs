//! Streaming ZIP writer that reproduces upstream's archive layout byte for byte
//! (`Zstream.zip/1` with `Zstream.Coder.Stored` and `zip64: false`), and a small reader
//! for uploaded archives.
//!
//! Layout per entry: local file header with CRC and sizes zeroed, flags `0x0808` (data
//! descriptor + UTF-8 names), method 0 (stored), version needed 20, no extra field; the raw
//! data; a 16-byte data descriptor with signature. Then the central directory (version made
//! by 52, external attributes `0o100644 << 16`) and an end record whose comment is
//! `Created by Zstream`.

use std::io::{self, Read, Seek, SeekFrom, Write};

pub const COMMENT: &[u8] = b"Created by Zstream";

/// DOS date and time fields of a naive local timestamp.
#[derive(Clone, Copy, Debug)]
pub struct DosTime {
    pub time: u16,
    pub date: u16,
}

impl DosTime {
    pub fn from_datetime(t: time::PrimitiveDateTime) -> Self {
        let time = (t.second() / 2) as u16 + ((t.minute() as u16) << 5) + ((t.hour() as u16) << 11);
        let date = t.day() as u16
            + ((u8::from(t.month()) as u16) << 5)
            + (((t.year() - 1980).max(0) as u16) << 9);
        Self { time, date }
    }
}

struct Done {
    name: Vec<u8>,
    crc: u32,
    size: u64,
    offset: u64,
    mtime: DosTime,
}

pub struct ZipWriter<W: Write> {
    w: W,
    pos: u64,
    done: Vec<Done>,
    cur: Option<(Done, crc32fast::Hasher)>,
}

impl<W: Write> ZipWriter<W> {
    pub fn new(w: W) -> Self {
        Self {
            w,
            pos: 0,
            done: Vec::new(),
            cur: None,
        }
    }

    fn put(&mut self, b: &[u8]) -> io::Result<()> {
        self.w.write_all(b)?;
        self.pos += b.len() as u64;
        Ok(())
    }

    pub fn start_entry(&mut self, name: &str, mtime: DosTime) -> io::Result<()> {
        assert!(self.cur.is_none(), "previous entry not finished");
        let name = name.as_bytes().to_vec();
        let mut h = Vec::with_capacity(30 + name.len());
        h.extend_from_slice(&0x04034B50u32.to_le_bytes());
        h.extend_from_slice(&20u16.to_le_bytes());
        h.extend_from_slice(&0x0808u16.to_le_bytes());
        h.extend_from_slice(&0u16.to_le_bytes());
        h.extend_from_slice(&mtime.time.to_le_bytes());
        h.extend_from_slice(&mtime.date.to_le_bytes());
        h.extend_from_slice(&[0; 12]);
        h.extend_from_slice(&(name.len() as u16).to_le_bytes());
        h.extend_from_slice(&0u16.to_le_bytes());
        h.extend_from_slice(&name);
        let offset = self.pos;
        self.put(&h)?;
        self.cur = Some((
            Done {
                name,
                crc: 0,
                size: 0,
                offset,
                mtime,
            },
            crc32fast::Hasher::new(),
        ));
        Ok(())
    }

    pub fn write_data(&mut self, data: &[u8]) -> io::Result<()> {
        let (d, h) = self.cur.as_mut().expect("no entry started");
        h.update(data);
        d.size += data.len() as u64;
        self.w.write_all(data)?;
        self.pos += data.len() as u64;
        Ok(())
    }

    pub fn finish_entry(&mut self) -> io::Result<()> {
        let (mut d, h) = self.cur.take().expect("no entry started");
        if d.size > u32::MAX as u64 || self.pos > u32::MAX as u64 {
            // Upstream does not enable zip64 either; such an archive would be corrupt there.
            return Err(io::Error::other("export larger than 4 GiB needs zip64"));
        }
        d.crc = h.finalize();
        let mut b = Vec::with_capacity(16);
        b.extend_from_slice(&0x08074B50u32.to_le_bytes());
        b.extend_from_slice(&d.crc.to_le_bytes());
        b.extend_from_slice(&(d.size as u32).to_le_bytes());
        b.extend_from_slice(&(d.size as u32).to_le_bytes());
        self.put(&b)?;
        self.done.push(d);
        Ok(())
    }

    pub fn finish(mut self) -> io::Result<W> {
        assert!(self.cur.is_none(), "entry not finished");
        let cd_start = self.pos;
        let entries = std::mem::take(&mut self.done);
        for d in &entries {
            let mut h = Vec::with_capacity(46 + d.name.len());
            h.extend_from_slice(&0x02014B50u32.to_le_bytes());
            h.extend_from_slice(&52u16.to_le_bytes());
            h.extend_from_slice(&20u16.to_le_bytes());
            h.extend_from_slice(&0x0808u16.to_le_bytes());
            h.extend_from_slice(&0u16.to_le_bytes());
            h.extend_from_slice(&d.mtime.time.to_le_bytes());
            h.extend_from_slice(&d.mtime.date.to_le_bytes());
            h.extend_from_slice(&d.crc.to_le_bytes());
            h.extend_from_slice(&(d.size as u32).to_le_bytes());
            h.extend_from_slice(&(d.size as u32).to_le_bytes());
            h.extend_from_slice(&(d.name.len() as u16).to_le_bytes());
            h.extend_from_slice(&0u16.to_le_bytes()); // extra
            h.extend_from_slice(&0u16.to_le_bytes()); // comment
            h.extend_from_slice(&0u16.to_le_bytes()); // disk
            h.extend_from_slice(&0u16.to_le_bytes()); // internal attrs
            h.extend_from_slice(&((0o100644u32) << 16).to_le_bytes());
            h.extend_from_slice(&(d.offset as u32).to_le_bytes());
            h.extend_from_slice(&d.name);
            self.put(&h)?;
        }
        let cd_size = self.pos - cd_start;
        let n = entries.len().min(0xFFFF) as u16;
        let mut e = Vec::with_capacity(22 + COMMENT.len());
        e.extend_from_slice(&0x06054B50u32.to_le_bytes());
        e.extend_from_slice(&0u16.to_le_bytes());
        e.extend_from_slice(&0u16.to_le_bytes());
        e.extend_from_slice(&n.to_le_bytes());
        e.extend_from_slice(&n.to_le_bytes());
        e.extend_from_slice(&(cd_size.min(0xFFFF_FFFF) as u32).to_le_bytes());
        e.extend_from_slice(&(cd_start.min(0xFFFF_FFFF) as u32).to_le_bytes());
        e.extend_from_slice(&(COMMENT.len() as u16).to_le_bytes());
        e.extend_from_slice(COMMENT);
        self.put(&e)?;
        self.w.flush()?;
        Ok(self.w)
    }
}

/// An entry found in an uploaded archive's central directory.
#[derive(Debug, Clone)]
pub struct Entry {
    pub name: String,
    pub method: u16,
    pub compressed_size: u64,
    pub size: u64,
    pub crc: u32,
    local_offset: u64,
}

/// Lists entries from the central directory (stored and deflated entries; no zip64).
pub fn list_entries<R: Read + Seek>(r: &mut R) -> io::Result<Vec<Entry>> {
    let len = r.seek(SeekFrom::End(0))?;
    let tail_len = len.min(22 + 0xFFFF);
    r.seek(SeekFrom::Start(len - tail_len))?;
    let mut tail = vec![0; tail_len as usize];
    r.read_exact(&mut tail)?;
    let eocd = (0..=tail.len().saturating_sub(22))
        .rev()
        .find(|&i| tail[i..i + 4] == 0x06054B50u32.to_le_bytes())
        .ok_or_else(|| invalid("not a zip archive (no end of central directory)"))?;
    let e = &tail[eocd..];
    let count = u16le(e, 10) as usize;
    let cd_size = u32le(e, 12) as u64;
    let cd_off = u32le(e, 16) as u64;
    r.seek(SeekFrom::Start(cd_off))?;
    let mut cd = vec![0; cd_size as usize];
    r.read_exact(&mut cd)?;
    let mut out = Vec::with_capacity(count);
    let mut p = 0;
    for _ in 0..count {
        if cd.len() < p + 46 || cd[p..p + 4] != 0x02014B50u32.to_le_bytes() {
            return Err(invalid("corrupt central directory"));
        }
        let h = &cd[p..];
        let name_len = u16le(h, 28) as usize;
        let extra_len = u16le(h, 30) as usize;
        let comment_len = u16le(h, 32) as usize;
        let name = String::from_utf8_lossy(&h[46..46 + name_len]).into_owned();
        out.push(Entry {
            name,
            method: u16le(h, 10),
            crc: u32le(h, 16),
            compressed_size: u32le(h, 20) as u64,
            size: u32le(h, 24) as u64,
            local_offset: u32le(h, 42) as u64,
        });
        p += 46 + name_len + extra_len + comment_len;
    }
    Ok(out)
}

/// Opens an entry's data for reading. The data is checked against the CRC at the end.
pub fn open_entry<'a, R: Read + Seek>(r: &'a mut R, e: &Entry) -> io::Result<Box<dyn Read + 'a>> {
    r.seek(SeekFrom::Start(e.local_offset))?;
    let mut h = [0u8; 30];
    r.read_exact(&mut h)?;
    if h[0..4] != 0x04034B50u32.to_le_bytes() {
        return Err(invalid("corrupt local header"));
    }
    let skip = u16le(&h, 26) as i64 + u16le(&h, 28) as i64;
    r.seek(SeekFrom::Current(skip))?;
    let raw = r.take(e.compressed_size);
    let inner: Box<dyn Read + 'a> = match e.method {
        0 => Box::new(raw),
        8 => Box::new(flate2::read::DeflateDecoder::new(raw)),
        m => return Err(invalid(&format!("unsupported compression method {m}"))),
    };
    Ok(Box::new(CrcCheck {
        inner,
        h: crc32fast::Hasher::new(),
        want: e.crc,
        left: e.size,
    }))
}

struct CrcCheck<R> {
    inner: R,
    h: crc32fast::Hasher,
    want: u32,
    left: u64,
}

impl<R: Read> Read for CrcCheck<R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.h.update(&buf[..n]);
        self.left = self.left.saturating_sub(n as u64);
        if n == 0 && !buf.is_empty() && self.h.clone().finalize() != self.want {
            return Err(invalid("CRC mismatch in zip entry"));
        }
        Ok(n)
    }
}

fn invalid(msg: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, msg.to_string())
}
fn u16le(b: &[u8], i: usize) -> u16 {
    u16::from_le_bytes([b[i], b[i + 1]])
}
fn u32le(b: &[u8], i: usize) -> u32 {
    u32::from_le_bytes([b[i], b[i + 1], b[i + 2], b[i + 3]])
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn roundtrip_and_layout() {
        let t = time::macros::datetime!(2024-12-31 13:45:10);
        let mut z = ZipWriter::new(Vec::new());
        z.start_entry("1.csv", DosTime::from_datetime(t)).unwrap();
        z.write_data(b"\"number\"\n0\n1\n2\n").unwrap();
        z.finish_entry().unwrap();
        z.start_entry("2.csv", DosTime::from_datetime(t)).unwrap();
        z.finish_entry().unwrap();
        let bytes = z.finish().unwrap();
        // local header: version 20, flags 0x0808, stored
        assert_eq!(&bytes[4..8], &[20, 0, 0x08, 0x08]);
        assert!(bytes.ends_with(COMMENT));
        let mut c = Cursor::new(bytes);
        let es = list_entries(&mut c).unwrap();
        assert_eq!(
            es.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(),
            ["1.csv", "2.csv"]
        );
        let mut s = String::new();
        open_entry(&mut c, &es[0])
            .unwrap()
            .read_to_string(&mut s)
            .unwrap();
        assert_eq!(s, "\"number\"\n0\n1\n2\n");
    }
}
