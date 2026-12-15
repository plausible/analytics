//! Bounded flat-arena string interner with `Sym(u16)` handles (2 bytes per string!).
//!
//! Stores all interned strings contiguously inside a single `Vec<u8>` byte arena so thousands
//! of sessions share one read-only copy of every hostname, country, region, browser, OS, source,
//! UTM tag, and path with zero per-session heap allocations.

use std::collections::HashMap;
use std::sync::{OnceLock, RwLock};

/// Compact 16-bit interned string handle. `Sym::EMPTY` (`0`) always resolves to `""`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
#[repr(transparent)]
pub struct Sym(pub u16);

impl Sym {
    pub const EMPTY: Sym = Sym(0);

    #[inline]
    pub fn is_empty(self) -> bool {
        self.0 == 0
    }
}

/// Hard cap on unique interned strings and total arena bytes so adversarial high-cardinality
/// traffic (random paths / referrers) can never grow memory unboundedly.
const MAX_SYMS: usize = 32_768;
const MAX_ARENA_BYTES: usize = 2 * 1024 * 1024; // 2 MB absolute ceiling

struct Arena {
    /// Contiguous UTF-8 storage for all interned strings.
    bytes: Vec<u8>,
    /// `(offset, len)` into `bytes` indexed by `Sym.0`. Slot 0 is `(0, 0)` = `""`.
    spans: Vec<(u32, u16)>,
    /// `hash64(str) -> list or single Sym` (open-addressed / HashMap with collision check).
    /// Using exact `(hash64 -> Sym)` with linear fallback vector on rare hash collision.
    map: HashMap<u64, u16>,
    collisions: Vec<(u64, u16)>,
}

impl Arena {
    fn new() -> Self {
        Self {
            bytes: Vec::new(),
            spans: vec![(0, 0)],
            map: HashMap::new(),
            collisions: Vec::new(),
        }
    }

    #[inline]
    fn get_str(&self, sym: Sym) -> &str {
        let Some(&(off, len)) = self.spans.get(sym.0 as usize) else {
            return "";
        };
        let s = off as usize;
        let e = s + len as usize;
        // SAFETY: only valid UTF-8 &str bytes are ever pushed to `self.bytes`.
        unsafe { std::str::from_utf8_unchecked(&self.bytes[s..e]) }
    }

    #[inline]
    fn find(&self, s: &str, h: u64) -> Option<Sym> {
        if let Some(&id) = self.map.get(&h) {
            if self.get_str(Sym(id)) == s {
                return Some(Sym(id));
            }
            for &(ch, cid) in &self.collisions {
                if ch == h && self.get_str(Sym(cid)) == s {
                    return Some(Sym(cid));
                }
            }
        }
        None
    }

    fn insert(&mut self, s: &str, h: u64) -> Option<Sym> {
        if let Some(existing) = self.find(s, h) {
            return Some(existing);
        }
        if s.len() > u16::MAX as usize
            || self.spans.len() >= MAX_SYMS
            || self.bytes.len() + s.len() > MAX_ARENA_BYTES
        {
            return None;
        }
        let id = self.spans.len() as u16;
        let off = self.bytes.len() as u32;
        self.bytes.extend_from_slice(s.as_bytes());
        self.spans.push((off, s.len() as u16));
        if let std::collections::hash_map::Entry::Vacant(e) = self.map.entry(h) {
            e.insert(id);
        } else {
            self.collisions.push((h, id));
        }
        Some(Sym(id))
    }
}

#[inline]
pub fn hash64(bytes: &[u8]) -> u64 {
    // Fast FNV-1a + avalanche mix (zero dependency, ~2 ns for short strings).
    let mut h: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x0000_0100_0000_01b3);
    }
    h ^= h >> 33;
    h = h.wrapping_mul(0xff51_afd7_ed55_8ccd);
    h ^= h >> 33;
    h
}

pub struct Interner {
    inner: RwLock<Arena>,
}

impl Interner {
    pub fn global() -> &'static Self {
        static G: OnceLock<Interner> = OnceLock::new();
        G.get_or_init(|| Interner {
            inner: RwLock::new(Arena::new()),
        })
    }

    /// Interns `s`, returning `Sym::EMPTY` if empty or if the bounded arena is full.
    #[inline]
    pub fn intern(&self, s: &str) -> Sym {
        self.try_intern(s).unwrap_or(Sym::EMPTY)
    }

    /// Interns `s`, returning `None` only if the bounded arena is full and `s` is not yet present.
    #[inline]
    pub fn try_intern(&self, s: &str) -> Option<Sym> {
        if s.is_empty() {
            return Some(Sym::EMPTY);
        }
        let h = hash64(s.as_bytes());
        {
            let r = self.inner.read().unwrap();
            if let Some(sym) = r.find(s, h) {
                return Some(sym);
            }
        }
        let mut w = self.inner.write().unwrap();
        w.insert(s, h)
    }

    /// Runs `f` with a zero-copy `&str` slice for `sym` under a shared read lock.
    #[inline]
    pub fn with_str<R>(&self, sym: Sym, f: impl FnOnce(&str) -> R) -> R {
        if sym.is_empty() {
            return f("");
        }
        let r = self.inner.read().unwrap();
        f(r.get_str(sym))
    }

    /// Runs `f` with a snapshot reader handle so a batch (e.g. flushing 1,000 sessions) takes
    /// the read lock ONLY ONCE instead of per field!
    #[inline]
    pub fn read_batch<R>(&self, f: impl FnOnce(InternRead<'_>) -> R) -> R {
        let guard = self.inner.read().unwrap();
        f(InternRead { guard })
    }

    /// Copies the string out (cold paths / tests only).
    pub fn resolve_owned(&self, sym: Sym) -> String {
        self.with_str(sym, str::to_string)
    }
}

pub struct InternRead<'a> {
    guard: std::sync::RwLockReadGuard<'a, Arena>,
}

impl<'a> InternRead<'a> {
    #[inline]
    pub fn get(&self, sym: Sym) -> &str {
        self.guard.get_str(sym)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip() {
        let it = Interner {
            inner: RwLock::new(Arena::new()),
        };
        assert_eq!(it.intern(""), Sym::EMPTY);
        let a = it.intern("Chrome");
        let b = it.intern("Chrome");
        let c = it.intern("Firefox");
        assert_eq!(a, b);
        assert_ne!(a, c);
        assert_eq!(it.resolve_owned(a), "Chrome");
        assert_eq!(it.resolve_owned(c), "Firefox");
        assert_eq!(it.resolve_owned(Sym::EMPTY), "");
    }
}
