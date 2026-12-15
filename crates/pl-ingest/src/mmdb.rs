//! Zero-mmap MaxMind DB (MMDB v2) reader using positioned file reads (`pread` / `seek_read`).
//!
//! Why: `mmap`-ing a 6 MB `dbip-country.mmdb` or 70 MB `GeoLite2-City.mmdb` pulls megabytes
//! of resident file pages directly into container RSS / `VmRSS`. Reading only the tree path
//! on demand via `pread` — accelerated by a tiny 16 KB cache of the top tree levels — adds
//! **~16 KB** to `VmRSS` regardless of whether the `.mmdb` file is 6 MB or 70 MB!

use std::fs::File;
use std::io;
use std::net::IpAddr;
use std::path::Path;

const METADATA_MARKER: &[u8] = b"\xAB\xCD\xEFMaxMind.com";
/// Cache the first `TOP_CACHE_NODES` radix-tree nodes in RAM (2048 * 8 = 16 KB), eliminating
/// the first ~11 `pread` syscalls per IP lookup while keeping resident memory tiny.
const TOP_CACHE_NODES: u32 = 2048;

pub struct MmdbReader {
    file: File,
    file_len: u64,
    node_count: u32,
    record_size: u16,
    node_byte_size: u32,
    data_section_start: u64,
    ip_version: u16,
    ipv4_start_node: u32,
    /// Flat `(left, right)` pairs for `node_id < TOP_CACHE_NODES` (~16 KB total).
    top_nodes: Vec<(u32, u32)>,
}

#[derive(Debug, Default, Clone)]
pub struct MmdbRecord {
    pub country_code: String,
    pub registered_country_code: String,
    pub subdiv1_code: String,
    pub subdiv1_name: String,
    pub subdiv2_code: String,
    pub city_geoname_id: i32,
    pub city_name: String,
    pub is_anonymous_vpn: bool,
}

#[cfg(unix)]
#[inline]
fn read_exact_at(file: &File, mut offset: u64, mut buf: &mut [u8]) -> io::Result<()> {
    use std::os::unix::fs::FileExt;
    while !buf.is_empty() {
        let n = file.read_at(buf, offset)?;
        if n == 0 {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "eof"));
        }
        offset += n as u64;
        buf = &mut buf[n..];
    }
    Ok(())
}

#[cfg(windows)]
#[inline]
fn read_exact_at(file: &File, mut offset: u64, mut buf: &mut [u8]) -> io::Result<()> {
    use std::os::windows::fs::FileExt;
    while !buf.is_empty() {
        let n = file.seek_read(buf, offset)?;
        if n == 0 {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "eof"));
        }
        offset += n as u64;
        buf = &mut buf[n..];
    }
    Ok(())
}

impl MmdbReader {
    pub fn open(path: &Path) -> io::Result<Self> {
        let file = File::open(path)?;
        let file_len = file.metadata()?.len();
        let tail_len = file_len.min(128 * 1024) as usize;
        let tail_start = file_len - tail_len as u64;
        let mut tail = vec![0u8; tail_len];
        read_exact_at(&file, tail_start, &mut tail)?;

        let marker_pos = tail
            .windows(METADATA_MARKER.len())
            .rposition(|w| w == METADATA_MARKER)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "missing MMDB metadata"))?;
        let meta_slice = &tail[marker_pos + METADATA_MARKER.len()..];

        let mut node_count = 0u32;
        let mut record_size = 0u16;
        let mut ip_version = 4u16;
        let mut dec = SliceDecoder {
            buf: meta_slice,
            pos: 0,
        };
        dec.parse_metadata(&mut node_count, &mut record_size, &mut ip_version)?;
        if node_count == 0 || !matches!(record_size, 24 | 28 | 32) {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsupported MMDB metadata: nodes={node_count} record_size={record_size}"),
            ));
        }

        let node_byte_size = (record_size as u32 * 2) / 8;
        let search_tree_size = node_count as u64 * node_byte_size as u64;
        let data_section_start = search_tree_size + 16;

        // Pre-read top radix-tree nodes in one sequential read (~16 KB RAM).
        let cached_count = node_count.min(TOP_CACHE_NODES);
        let mut raw_top = vec![0u8; cached_count as usize * node_byte_size as usize];
        read_exact_at(&file, 0, &mut raw_top)?;
        let mut top_nodes = Vec::with_capacity(cached_count as usize);
        for chunk in raw_top.chunks_exact(node_byte_size as usize) {
            top_nodes.push((
                decode_record(chunk, record_size, false),
                decode_record(chunk, record_size, true),
            ));
        }
        drop(raw_top);
        drop(tail);

        let mut reader = Self {
            file,
            file_len,
            node_count,
            record_size,
            node_byte_size,
            data_section_start,
            ip_version,
            ipv4_start_node: 0,
            top_nodes,
        };

        if ip_version == 6 {
            let mut node = 0u32;
            for _ in 0..96 {
                if node >= reader.node_count {
                    break;
                }
                node = reader.read_node(node, false)?;
            }
            reader.ipv4_start_node = node;
        }
        Ok(reader)
    }

    #[inline]
    fn read_node(&self, node: u32, bit: bool) -> io::Result<u32> {
        if let Some(&(l, r)) = self.top_nodes.get(node as usize) {
            return Ok(if bit { r } else { l });
        }
        let mut buf = [0u8; 8];
        let n = self.node_byte_size as usize;
        read_exact_at(
            &self.file,
            node as u64 * self.node_byte_size as u64,
            &mut buf[..n],
        )?;
        Ok(decode_record(&buf[..n], self.record_size, bit))
    }

    pub fn lookup(&self, ip: IpAddr) -> Option<MmdbRecord> {
        let mut node = match ip {
            IpAddr::V4(_) => self.ipv4_start_node,
            IpAddr::V6(_) if self.ip_version == 6 => 0,
            IpAddr::V6(_) => return None,
        };
        let octets_v4;
        let octets_v6;
        let bytes: &[u8] = match ip {
            IpAddr::V4(v4) => {
                octets_v4 = v4.octets();
                &octets_v4
            }
            IpAddr::V6(v6) => {
                octets_v6 = v6.octets();
                &octets_v6
            }
        };

        for &byte in bytes {
            for shift in (0..8).rev() {
                if node >= self.node_count {
                    break;
                }
                let bit = ((byte >> shift) & 1) != 0;
                node = self.read_node(node, bit).ok()?;
            }
            if node >= self.node_count {
                break;
            }
        }

        if node == self.node_count {
            return None; // Not found
        }
        let rel = (node as u64).checked_sub(self.node_count as u64 + 16)?;
        let abs = self.data_section_start + rel;
        if abs >= self.file_len {
            return None;
        }
        let mut rec = MmdbRecord::default();
        self.decode_root_map(abs, &mut rec).ok()?;
        Some(rec)
    }

    fn decode_root_map(&self, abs_offset: u64, rec: &mut MmdbRecord) -> io::Result<()> {
        let mut dec = FileDecoder::new(self, abs_offset);
        dec.parse_top_record(rec)
    }
}

#[inline]
fn decode_record(chunk: &[u8], record_size: u16, right: bool) -> u32 {
    match record_size {
        24 => {
            if !right {
                ((chunk[0] as u32) << 16) | ((chunk[1] as u32) << 8) | (chunk[2] as u32)
            } else {
                ((chunk[3] as u32) << 16) | ((chunk[4] as u32) << 8) | (chunk[5] as u32)
            }
        }
        28 => {
            if !right {
                let mid = (chunk[3] as u32) >> 4;
                (mid << 24)
                    | ((chunk[0] as u32) << 16)
                    | ((chunk[1] as u32) << 8)
                    | (chunk[2] as u32)
            } else {
                let mid = (chunk[3] as u32) & 0x0f;
                (mid << 24)
                    | ((chunk[4] as u32) << 16)
                    | ((chunk[5] as u32) << 8)
                    | (chunk[6] as u32)
            }
        }
        32 => {
            if !right {
                u32::from_be_bytes([chunk[0], chunk[1], chunk[2], chunk[3]])
            } else {
                u32::from_be_bytes([chunk[4], chunk[5], chunk[6], chunk[7]])
            }
        }
        _ => 0,
    }
}

// ---------- MMDB data section decoding ----------

const TY_EXTENDED: u8 = 0;
const TY_POINTER: u8 = 1;
const TY_UTF8_STRING: u8 = 2;
const TY_DOUBLE: u8 = 3;
const TY_BYTES: u8 = 4;
const TY_UINT16: u8 = 5;
const TY_UINT32: u8 = 6;
const TY_MAP: u8 = 7;
const TY_INT32: u8 = 8;
const TY_UINT64: u8 = 9;
const TY_UINT128: u8 = 10;
const TY_ARRAY: u8 = 11;
const TY_DATA_CACHE_CONTAINER: u8 = 12;
const TY_END_MARKER: u8 = 13;
const TY_BOOLEAN: u8 = 14;
const TY_FLOAT: u8 = 15;

struct SliceDecoder<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> SliceDecoder<'a> {
    fn read_u8(&mut self) -> io::Result<u8> {
        let b = *self
            .buf
            .get(self.pos)
            .ok_or_else(|| io::Error::new(io::ErrorKind::UnexpectedEof, "eof"))?;
        self.pos += 1;
        Ok(b)
    }

    fn read_bytes(&mut self, n: usize) -> io::Result<&'a [u8]> {
        let end = self.pos + n;
        let s = self
            .buf
            .get(self.pos..end)
            .ok_or_else(|| io::Error::new(io::ErrorKind::UnexpectedEof, "eof"))?;
        self.pos = end;
        Ok(s)
    }

    fn read_header(&mut self) -> io::Result<(u8, usize)> {
        let ctrl = self.read_u8()?;
        let mut ty = ctrl >> 5;
        if ty == TY_EXTENDED {
            ty = self.read_u8()? + 7;
        }
        let mut size = (ctrl & 0x1f) as usize;
        if ty == TY_POINTER {
            return Ok((ty, ctrl as usize));
        }
        if size >= 29 {
            size = match size {
                29 => 29 + self.read_u8()? as usize,
                30 => {
                    let b = self.read_bytes(2)?;
                    285 + u16::from_be_bytes([b[0], b[1]]) as usize
                }
                _ => {
                    let b = self.read_bytes(3)?;
                    65_821 + (((b[0] as usize) << 16) | ((b[1] as usize) << 8) | (b[2] as usize))
                }
            };
        }
        Ok((ty, size))
    }

    fn read_uint(&mut self, len: usize) -> io::Result<u64> {
        let b = self.read_bytes(len)?;
        let mut v = 0u64;
        for &x in b {
            v = (v << 8) | x as u64;
        }
        Ok(v)
    }

    fn skip_value(&mut self) -> io::Result<()> {
        let (ty, size) = self.read_header()?;
        match ty {
            TY_POINTER => {
                let ptr_size = (size >> 3) & 0x3;
                let extra = match ptr_size {
                    0 => 1,
                    1 => 2,
                    2 => 3,
                    _ => 4,
                };
                self.read_bytes(extra)?;
            }
            TY_UTF8_STRING | TY_BYTES | TY_UINT16 | TY_UINT32 | TY_INT32 | TY_UINT64
            | TY_UINT128 => {
                self.read_bytes(size)?;
            }
            TY_DOUBLE => {
                self.read_bytes(8)?;
            }
            TY_FLOAT => {
                self.read_bytes(4)?;
            }
            TY_BOOLEAN | TY_END_MARKER => {}
            TY_MAP => {
                for _ in 0..size {
                    self.skip_value()?;
                    self.skip_value()?;
                }
            }
            TY_ARRAY | TY_DATA_CACHE_CONTAINER => {
                for _ in 0..size {
                    self.skip_value()?;
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn parse_metadata(
        &mut self,
        node_count: &mut u32,
        record_size: &mut u16,
        ip_version: &mut u16,
    ) -> io::Result<()> {
        let (ty, pairs) = self.read_header()?;
        if ty != TY_MAP {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "metadata not a map",
            ));
        }
        for _ in 0..pairs {
            let (kty, klen) = self.read_header()?;
            if kty != TY_UTF8_STRING {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "metadata key not utf8",
                ));
            }
            let key = std::str::from_utf8(self.read_bytes(klen)?).unwrap_or("");
            match key {
                "node_count" => {
                    let (_, len) = self.read_header()?;
                    *node_count = self.read_uint(len)? as u32;
                }
                "record_size" => {
                    let (_, len) = self.read_header()?;
                    *record_size = self.read_uint(len)? as u16;
                }
                "ip_version" => {
                    let (_, len) = self.read_header()?;
                    *ip_version = self.read_uint(len)? as u16;
                }
                _ => self.skip_value()?,
            }
        }
        Ok(())
    }
}

/// Stack-buffered positioned reader over the MMDB data section (resolves pointers via `pread`
/// with zero heap allocations for records under 512 bytes).
struct FileDecoder<'a> {
    reader: &'a MmdbReader,
    buf: [u8; 512],
    buf_start: u64,
    buf_len: usize,
    pos: u64,
}

impl<'a> FileDecoder<'a> {
    fn new(reader: &'a MmdbReader, abs_offset: u64) -> Self {
        Self {
            reader,
            buf: [0u8; 512],
            buf_start: 0,
            buf_len: 0,
            pos: abs_offset,
        }
    }

    #[inline]
    fn ensure(&mut self, n: usize) -> io::Result<()> {
        if self.pos >= self.buf_start
            && (self.pos - self.buf_start) as usize + n <= self.buf_len
        {
            return Ok(());
        }
        let avail = (self.reader.file_len.saturating_sub(self.pos)).min(self.buf.len() as u64)
            as usize;
        if avail < n {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "eof"));
        }
        read_exact_at(&self.reader.file, self.pos, &mut self.buf[..avail])?;
        self.buf_start = self.pos;
        self.buf_len = avail;
        Ok(())
    }

    #[inline]
    fn read_u8(&mut self) -> io::Result<u8> {
        self.ensure(1)?;
        let b = self.buf[(self.pos - self.buf_start) as usize];
        self.pos += 1;
        Ok(b)
    }

    fn read_into(&mut self, dst: &mut [u8]) -> io::Result<()> {
        if dst.len() <= self.buf.len() {
            self.ensure(dst.len())?;
            let off = (self.pos - self.buf_start) as usize;
            dst.copy_from_slice(&self.buf[off..off + dst.len()]);
            self.pos += dst.len() as u64;
        } else {
            read_exact_at(&self.reader.file, self.pos, dst)?;
            self.pos += dst.len() as u64;
        }
        Ok(())
    }

    fn read_header(&mut self) -> io::Result<(u8, usize)> {
        let ctrl = self.read_u8()?;
        let mut ty = ctrl >> 5;
        if ty == TY_EXTENDED {
            ty = self.read_u8()? + 7;
        }
        if ty == TY_POINTER {
            let ptr = self.read_pointer(ctrl)?;
            return Ok((TY_POINTER, ptr as usize));
        }
        let mut size = (ctrl & 0x1f) as usize;
        if size >= 29 {
            size = match size {
                29 => 29 + self.read_u8()? as usize,
                30 => {
                    let mut b = [0u8; 2];
                    self.read_into(&mut b)?;
                    285 + u16::from_be_bytes(b) as usize
                }
                _ => {
                    let mut b = [0u8; 3];
                    self.read_into(&mut b)?;
                    65_821 + (((b[0] as usize) << 16) | ((b[1] as usize) << 8) | (b[2] as usize))
                }
            };
        }
        Ok((ty, size))
    }

    fn read_pointer(&mut self, ctrl: u8) -> io::Result<u64> {
        let ptr_size = (ctrl >> 3) & 0x3;
        let val = (ctrl & 0x7) as u64;
        let rel = match ptr_size {
            0 => (val << 8) | self.read_u8()? as u64,
            1 => {
                let mut b = [0u8; 2];
                self.read_into(&mut b)?;
                ((val << 16) | ((b[0] as u64) << 8) | b[1] as u64) + 2048
            }
            2 => {
                let mut b = [0u8; 3];
                self.read_into(&mut b)?;
                ((val << 24) | ((b[0] as u64) << 16) | ((b[1] as u64) << 8) | b[2] as u64)
                    + 526_336
            }
            _ => {
                let mut b = [0u8; 4];
                self.read_into(&mut b)?;
                u32::from_be_bytes(b) as u64
            }
        };
        Ok(self.reader.data_section_start + rel)
    }

    /// Reads header, transparently following one level of MMDB pointer and returning
    /// `(ty, size, saved_return_pos_if_jumped)`.
    fn enter(&mut self) -> io::Result<(u8, usize, Option<u64>)> {
        let (ty, val) = self.read_header()?;
        if ty == TY_POINTER {
            let ret = self.pos;
            self.pos = val as u64;
            let (ty2, size2) = self.read_header()?;
            Ok((ty2, size2, Some(ret)))
        } else {
            Ok((ty, val, None))
        }
    }

    #[inline]
    fn leave(&mut self, ret: Option<u64>) {
        if let Some(p) = ret {
            self.pos = p;
        }
    }

    fn read_string_buf(&mut self, out: &mut [u8; 128]) -> io::Result<usize> {
        let (ty, len, ret) = self.enter()?;
        let n = if ty == TY_UTF8_STRING && len <= out.len() {
            self.read_into(&mut out[..len])?;
            len
        } else {
            self.skip_body(ty, len)?;
            0
        };
        self.leave(ret);
        Ok(n)
    }

    fn read_string_owned(&mut self) -> io::Result<String> {
        let (ty, len, ret) = self.enter()?;
        let s = if ty == TY_UTF8_STRING && len <= 512 {
            let mut v = vec![0u8; len];
            self.read_into(&mut v)?;
            String::from_utf8(v).unwrap_or_default()
        } else {
            self.skip_body(ty, len)?;
            String::new()
        };
        self.leave(ret);
        Ok(s)
    }

    fn read_u32_val(&mut self) -> io::Result<u32> {
        let (ty, len, ret) = self.enter()?;
        let v = if matches!(ty, TY_UINT16 | TY_UINT32 | TY_UINT64) && len <= 8 {
            let mut b = [0u8; 8];
            self.read_into(&mut b[..len])?;
            let mut acc = 0u64;
            for &x in &b[..len] {
                acc = (acc << 8) | x as u64;
            }
            acc as u32
        } else {
            self.skip_body(ty, len)?;
            0
        };
        self.leave(ret);
        Ok(v)
    }

    fn read_bool_val(&mut self) -> io::Result<bool> {
        let (ty, size, ret) = self.enter()?;
        let v = if ty == TY_BOOLEAN {
            size != 0
        } else {
            self.skip_body(ty, size)?;
            false
        };
        self.leave(ret);
        Ok(v)
    }

    fn skip_value(&mut self) -> io::Result<()> {
        let (ty, size) = self.read_header()?;
        if ty == TY_POINTER {
            return Ok(());
        }
        self.skip_body(ty, size)
    }

    fn skip_body(&mut self, ty: u8, size: usize) -> io::Result<()> {
        match ty {
            TY_UTF8_STRING | TY_BYTES | TY_UINT16 | TY_UINT32 | TY_INT32 | TY_UINT64
            | TY_UINT128 => {
                self.pos += size as u64;
            }
            TY_DOUBLE => self.pos += 8,
            TY_FLOAT => self.pos += 4,
            TY_BOOLEAN | TY_END_MARKER | TY_POINTER => {}
            TY_MAP => {
                for _ in 0..size {
                    self.skip_value()?;
                    self.skip_value()?;
                }
            }
            TY_ARRAY | TY_DATA_CACHE_CONTAINER => {
                for _ in 0..size {
                    self.skip_value()?;
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn parse_top_record(&mut self, rec: &mut MmdbRecord) -> io::Result<()> {
        let (ty, pairs, ret) = self.enter()?;
        if ty != TY_MAP {
            self.leave(ret);
            return Ok(());
        }
        let mut kbuf = [0u8; 128];
        for _ in 0..pairs {
            let kn = self.read_string_buf(&mut kbuf)?;
            match &kbuf[..kn] {
                b"country" => self.parse_country(&mut rec.country_code)?,
                b"registered_country" => self.parse_country(&mut rec.registered_country_code)?,
                b"subdivisions" => self.parse_subdivisions(rec)?,
                b"city" => self.parse_city(rec)?,
                b"traits" => self.parse_traits(rec)?,
                _ => self.skip_value()?,
            }
        }
        self.leave(ret);
        Ok(())
    }

    fn parse_country(&mut self, out: &mut String) -> io::Result<()> {
        let (ty, pairs, ret) = self.enter()?;
        if ty != TY_MAP {
            self.skip_body(ty, pairs)?;
            self.leave(ret);
            return Ok(());
        }
        let mut kbuf = [0u8; 128];
        for _ in 0..pairs {
            let kn = self.read_string_buf(&mut kbuf)?;
            if &kbuf[..kn] == b"iso_code" {
                *out = self.read_string_owned()?;
            } else {
                self.skip_value()?;
            }
        }
        self.leave(ret);
        Ok(())
    }

    fn parse_names_en(&mut self, out: &mut String) -> io::Result<()> {
        let (ty, pairs, ret) = self.enter()?;
        if ty != TY_MAP {
            self.skip_body(ty, pairs)?;
            self.leave(ret);
            return Ok(());
        }
        let mut kbuf = [0u8; 128];
        for _ in 0..pairs {
            let kn = self.read_string_buf(&mut kbuf)?;
            if &kbuf[..kn] == b"en" {
                *out = self.read_string_owned()?;
            } else {
                self.skip_value()?;
            }
        }
        self.leave(ret);
        Ok(())
    }

    fn parse_subdivisions(&mut self, rec: &mut MmdbRecord) -> io::Result<()> {
        let (ty, len, ret) = self.enter()?;
        if ty != TY_ARRAY {
            self.skip_body(ty, len)?;
            self.leave(ret);
            return Ok(());
        }
        let mut kbuf = [0u8; 128];
        for idx in 0..len {
            if idx >= 2 {
                self.skip_value()?;
                continue;
            }
            let (mty, pairs, mret) = self.enter()?;
            if mty != TY_MAP {
                self.skip_body(mty, pairs)?;
                self.leave(mret);
                continue;
            }
            for _ in 0..pairs {
                let kn = self.read_string_buf(&mut kbuf)?;
                match (&kbuf[..kn], idx) {
                    (b"iso_code", 0) => rec.subdiv1_code = self.read_string_owned()?,
                    (b"names", 0) => self.parse_names_en(&mut rec.subdiv1_name)?,
                    (b"iso_code", 1) => rec.subdiv2_code = self.read_string_owned()?,
                    _ => self.skip_value()?,
                }
            }
            self.leave(mret);
        }
        self.leave(ret);
        Ok(())
    }

    fn parse_city(&mut self, rec: &mut MmdbRecord) -> io::Result<()> {
        let (ty, pairs, ret) = self.enter()?;
        if ty != TY_MAP {
            self.skip_body(ty, pairs)?;
            self.leave(ret);
            return Ok(());
        }
        let mut kbuf = [0u8; 128];
        for _ in 0..pairs {
            let kn = self.read_string_buf(&mut kbuf)?;
            match &kbuf[..kn] {
                b"geoname_id" => rec.city_geoname_id = self.read_u32_val()? as i32,
                b"names" => self.parse_names_en(&mut rec.city_name)?,
                _ => self.skip_value()?,
            }
        }
        self.leave(ret);
        Ok(())
    }

    fn parse_traits(&mut self, rec: &mut MmdbRecord) -> io::Result<()> {
        let (ty, pairs, ret) = self.enter()?;
        if ty != TY_MAP {
            self.skip_body(ty, pairs)?;
            self.leave(ret);
            return Ok(());
        }
        let mut kbuf = [0u8; 128];
        for _ in 0..pairs {
            let kn = self.read_string_buf(&mut kbuf)?;
            if &kbuf[..kn] == b"is_anonymous_vpn" {
                rec.is_anonymous_vpn = self.read_bool_val()?;
            } else {
                self.skip_value()?;
            }
        }
        self.leave(ret);
        Ok(())
    }
}
