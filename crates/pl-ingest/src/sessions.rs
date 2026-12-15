//! Sharded fixed-slab session store (`Plausible.Session.CacheStore`), 96 bytes per session,
//! ZERO per-session heap allocations!
//!
//! Architecture:
//! - 16 independent shards -> minimal lock contention under high concurrency (32+ VUs).
//! - Each shard starts empty (0 bytes RAM at idle) and grows lazily up to `capacity / 16`.
//! - Every string dimension is a 2-byte `Sym(u16)` interned handle.
//! - Dirty sessions are swept directly into the `sessions_v2_raw` COPY byte buffer on flush,
//!   deduplicating multiple events per session with zero struct cloning!
//! - Evicting a dirty slot immediately serializes it into the writer so zero updates are lost.

use std::collections::HashMap;
use std::sync::Mutex;

use pl_db::copy::{
    push_i32, push_i64, push_nullable_text_array, push_text, push_timestamp_unix, push_u32,
};
use pl_db::writer::WriterHandle;

use crate::channel::channel_str;
use crate::intern::{InternRead, Interner, Sym};
use crate::ua_fast::screen_size_str;

const IDLE_SECS: i64 = 30 * 60;
const SHARDS: usize = 16;

const FLAG_IS_BOUNCE: u8 = 1 << 0;
const FLAG_DIRTY: u8 = 1 << 1;
const FLAG_HAS_META: u8 = 1 << 2;

const CLICK_ID_NAMES: [&str; 7] = [
    "", "gclid", "gbraid", "wbraid", "msclkid", "fbclid", "twclid",
];

#[inline]
pub fn click_id_code(s: &str) -> u8 {
    match s {
        "gclid" => 1,
        "gbraid" => 2,
        "wbraid" => 3,
        "msclkid" => 4,
        "fbclid" => 5,
        "twclid" => 6,
        _ => 0,
    }
}

#[inline]
pub fn click_id_str(code: u8) -> &'static str {
    CLICK_ID_NAMES.get(code as usize).copied().unwrap_or("")
}

/// All attributes of an active visitor session packed into **88 bytes** (zero heap allocations).
#[derive(Debug, Clone, Copy)]
pub struct CompactSession {
    pub site_id: i64,
    pub user_id: i64,
    pub session_id: i64,
    pub start: i64,          // UTC unix seconds
    pub last_delta: i32,     // seconds since `start`
    pub pageviews: u32,
    pub events: u32,
    pub city_geoname_id: i32,
    pub hostname: Sym,
    pub exit_hostname: Sym,
    pub entry_page: Sym,
    pub exit_page: Sym,
    pub referrer: Sym,
    pub referrer_source: Sym,
    pub utm_medium: Sym,
    pub utm_source: Sym,
    pub utm_campaign: Sym,
    pub utm_content: Sym,
    pub utm_term: Sym,
    pub country_code: Sym,
    pub subdiv1: Sym,
    pub subdiv2: Sym,
    pub os: Sym,
    pub os_ver: Sym,
    pub browser: Sym,
    pub browser_ver: Sym,
    pub flags: u8,
    pub screen_size: u8,
    pub channel: u8,
    pub click_id: u8,
}

impl CompactSession {
    #[inline]
    pub fn last_ts(&self) -> i64 {
        self.start + self.last_delta as i64
    }

    #[inline]
    pub fn is_bounce(&self) -> bool {
        (self.flags & FLAG_IS_BOUNCE) != 0
    }

    #[inline]
    pub fn is_dirty(&self) -> bool {
        (self.flags & FLAG_DIRTY) != 0
    }

    #[inline]
    pub fn duration(&self) -> i64 {
        (self.last_delta as i64).abs()
    }
}

/// Attributes of an incoming event needed to create or update a `CompactSession`.
#[derive(Clone, Copy)]
pub struct IncomingEventAttrs {
    pub site_id: i64,
    pub user_id: i64,
    pub prev_user_id: Option<i64>,
    pub now_unix: i64,
    pub is_pageview: bool,
    pub is_engagement: bool,
    pub interactive: bool,
    pub hostname: Sym,
    pub pathname: Sym,
    pub referrer: Sym,
    pub referrer_source: Sym,
    pub click_id: u8,
    pub utm_medium: Sym,
    pub utm_source: Sym,
    pub utm_campaign: Sym,
    pub utm_content: Sym,
    pub utm_term: Sym,
    pub country_code: Sym,
    pub subdiv1: Sym,
    pub subdiv2: Sym,
    pub city_geoname_id: i32,
    pub screen_size: u8,
    pub os: Sym,
    pub os_ver: Sym,
    pub browser: Sym,
    pub browser_ver: Sym,
    pub channel: u8,
}

pub enum SessionOutcome {
    /// Session found/created; contains the authoritative session attributes to inherit onto the event.
    Active(CompactSession),
    /// Engagement event with no live session: upstream drops the event.
    NoSessionForEngagement,
}

type EntryMeta = (Box<[String]>, Box<[String]>);

struct Shard {
    cap: usize,
    /// Flat contiguous array of active sessions.
    slots: Vec<CompactSession>,
    /// Key `(site_id, user_id)` -> index into `slots`.
    index: HashMap<(i64, i64), u32>,
    /// Clock eviction hand.
    hand: usize,
    /// Rare entry custom properties (only populated when a session's first event had props).
    entry_meta: HashMap<(i64, i64), EntryMeta>,
}

impl Shard {
    fn new(cap: usize) -> Self {
        Self {
            cap: cap.max(1),
            slots: Vec::new(),
            index: HashMap::new(),
            hand: 0,
            entry_meta: HashMap::new(),
        }
    }

    fn find_idx(&self, site_id: i64, user_id: i64, now_unix: i64) -> Option<usize> {
        let &idx = self.index.get(&(site_id, user_id))?;
        let s = &self.slots[idx as usize];
        ((now_unix - s.last_ts()) <= IDLE_SECS).then_some(idx as usize)
    }

    fn remove_slot_at(&mut self, idx: usize) {
        let removed = self.slots.swap_remove(idx);
        self.index.remove(&(removed.site_id, removed.user_id));
        if (removed.flags & FLAG_HAS_META) != 0 {
            self.entry_meta.remove(&(removed.site_id, removed.session_id));
        }
        if idx < self.slots.len() {
            let moved = &self.slots[idx];
            self.index.insert((moved.site_id, moved.user_id), idx as u32);
        }
    }
}

pub struct SessionStore {
    shards: [Mutex<Shard>; SHARDS],
}

#[inline]
fn shard_of(site_id: i64, user_id: i64) -> usize {
    let h = (site_id as u64).wrapping_mul(0x9e37_79b9_7f4a_7c15) ^ (user_id as u64);
    ((h ^ (h >> 32)) as usize) & (SHARDS - 1)
}

impl SessionStore {
    pub fn new(total_capacity: usize) -> Self {
        let per = (total_capacity.max(SHARDS) + SHARDS - 1) / SHARDS;
        Self {
            shards: std::array::from_fn(|_| Mutex::new(Shard::new(per))),
        }
    }

    pub fn len(&self) -> usize {
        self.shards.iter().map(|s| s.lock().unwrap().slots.len()).sum()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Updates or creates the session for an incoming event.
    /// If `writer` is provided and a dirty slot must be evicted to make room, flushes the evicted
    /// slot straight into `writer` before overwriting.
    pub fn on_event(
        &self,
        ev: &IncomingEventAttrs,
        entry_meta: Option<(&[String], &[String])>,
        writer: Option<&WriterHandle>,
    ) -> SessionOutcome {
        let primary_shard = shard_of(ev.site_id, ev.user_id);

        // Midnight salt rotation check: if `prev_user_id` lives in a different shard, check it first
        // only when primary shard misses (avoiding two locks on the 99.9% common path!).
        let mut s_guard = self.shards[primary_shard].lock().unwrap();
        if let Some(idx) = s_guard.find_idx(ev.site_id, ev.user_id, ev.now_unix) {
            return apply_to_existing(&mut s_guard.slots[idx], ev);
        }

        if let Some(prev_uid) = ev.prev_user_id {
            if prev_uid != ev.user_id {
                let prev_shard = shard_of(ev.site_id, prev_uid);
                if prev_shard == primary_shard {
                    if let Some(idx) = s_guard.find_idx(ev.site_id, prev_uid, ev.now_unix) {
                        return apply_to_existing(&mut s_guard.slots[idx], ev);
                    }
                } else {
                    drop(s_guard);
                    {
                        let mut p_guard = self.shards[prev_shard].lock().unwrap();
                        if let Some(idx) = p_guard.find_idx(ev.site_id, prev_uid, ev.now_unix) {
                            return apply_to_existing(&mut p_guard.slots[idx], ev);
                        }
                    }
                    s_guard = self.shards[primary_shard].lock().unwrap();
                    if let Some(idx) = s_guard.find_idx(ev.site_id, ev.user_id, ev.now_unix) {
                        return apply_to_existing(&mut s_guard.slots[idx], ev);
                    }
                }
            }
        }

        if ev.is_engagement {
            return SessionOutcome::NoSessionForEngagement;
        }

        // Create a brand new CompactSession.
        let has_meta = entry_meta.is_some_and(|(k, _)| !k.is_empty());
        let is_bounce = ev.is_pageview || !ev.interactive;
        let mut flags = FLAG_DIRTY;
        if is_bounce {
            flags |= FLAG_IS_BOUNCE;
        }
        if has_meta {
            flags |= FLAG_HAS_META;
        }
        let session = CompactSession {
            site_id: ev.site_id,
            user_id: ev.user_id,
            session_id: rand::random::<i64>(),
            start: ev.now_unix,
            last_delta: 0,
            pageviews: u32::from(ev.is_pageview),
            events: 1,
            city_geoname_id: ev.city_geoname_id,
            hostname: if ev.is_pageview { ev.hostname } else { Sym::EMPTY },
            exit_hostname: if ev.is_pageview { ev.hostname } else { Sym::EMPTY },
            entry_page: if ev.is_pageview { ev.pathname } else { Sym::EMPTY },
            exit_page: if ev.is_pageview { ev.pathname } else { Sym::EMPTY },
            referrer: ev.referrer,
            referrer_source: ev.referrer_source,
            utm_medium: ev.utm_medium,
            utm_source: ev.utm_source,
            utm_campaign: ev.utm_campaign,
            utm_content: ev.utm_content,
            utm_term: ev.utm_term,
            country_code: ev.country_code,
            subdiv1: ev.subdiv1,
            subdiv2: ev.subdiv2,
            os: ev.os,
            os_ver: ev.os_ver,
            browser: ev.browser,
            browser_ver: ev.browser_ver,
            flags,
            screen_size: ev.screen_size,
            channel: ev.channel,
            click_id: ev.click_id,
        };

        // Check if an expired entry already exists for the same (site_id, user_id) -> overwrite slot!
        let evicted = if let Some(&old_idx) = s_guard.index.get(&(ev.site_id, ev.user_id)) {
            let old = s_guard.slots[old_idx as usize];
            let old_meta = if (old.flags & FLAG_HAS_META) != 0 {
                s_guard.entry_meta.remove(&(old.site_id, old.session_id))
            } else {
                None
            };
            s_guard.slots[old_idx as usize] = session;
            old.is_dirty().then_some((old, old_meta))
        } else if s_guard.slots.len() < s_guard.cap {
            let idx = s_guard.slots.len() as u32;
            s_guard.slots.push(session);
            s_guard.index.insert((session.site_id, session.user_id), idx);
            None
        } else {
            // Evict one slot via clock scan (prefer expired slots first, up to 8 probes).
            let len = s_guard.slots.len();
            let mut victim = s_guard.hand % len;
            for step in 0..8.min(len) {
                let probe = (s_guard.hand + step) % len;
                if (ev.now_unix - s_guard.slots[probe].last_ts()) > IDLE_SECS {
                    victim = probe;
                    break;
                }
            }
            s_guard.hand = (victim + 1) % len;
            let old = s_guard.slots[victim];
            s_guard.index.remove(&(old.site_id, old.user_id));
            let old_meta = if (old.flags & FLAG_HAS_META) != 0 {
                s_guard.entry_meta.remove(&(old.site_id, old.session_id))
            } else {
                None
            };
            s_guard.slots[victim] = session;
            s_guard
                .index
                .insert((session.site_id, session.user_id), victim as u32);
            old.is_dirty().then_some((old, old_meta))
        };

        if has_meta {
            if let Some((keys, vals)) = entry_meta {
                s_guard.entry_meta.insert(
                    (session.site_id, session.session_id),
                    (keys.to_vec().into_boxed_slice(), vals.to_vec().into_boxed_slice()),
                );
            }
        }
        drop(s_guard);

        // Flush any evicted dirty session outside the shard lock!
        if let (Some((old, old_meta)), Some(w)) = (evicted, writer) {
            Interner::global().read_batch(|intern| {
                w.push_session_with(|buf| {
                    encode_session_copy_row(buf, &old, old_meta.as_ref(), &intern);
                });
            });
        }

        SessionOutcome::Active(session)
    }

    /// Sweeps all dirty sessions across all 16 shards directly into `buf` (in `sessions_v2_raw`
    /// COPY text format), clearing their `DIRTY` flags. Takes the interner read lock ONCE.
    pub fn drain_dirty_into(&self, buf: &mut Vec<u8>) -> usize {
        let mut count = 0usize;
        Interner::global().read_batch(|intern| {
            for shard_lock in &self.shards {
                let mut shard = shard_lock.lock().unwrap();
                for i in 0..shard.slots.len() {
                    if (shard.slots[i].flags & FLAG_DIRTY) != 0 {
                        shard.slots[i].flags &= !FLAG_DIRTY;
                        let s = shard.slots[i];
                        let meta = if (s.flags & FLAG_HAS_META) != 0 {
                            shard.entry_meta.get(&(s.site_id, s.session_id))
                        } else {
                            None
                        };
                        encode_session_copy_row(buf, &s, meta, &intern);
                        count += 1;
                    }
                }
            }
        });
        count
    }

    /// Drops sessions idle > 30 min, flushing any dirty ones first, and shrinks empty shards
    /// back to 0 bytes so idle RSS drops back to baseline!
    pub fn evict_idle(&self, now_unix: i64, writer: Option<&WriterHandle>) -> usize {
        let mut removed = 0usize;
        for shard_lock in &self.shards {
            let mut dirty_evicted: Vec<(CompactSession, Option<EntryMeta>)> = Vec::new();
            {
                let mut shard = shard_lock.lock().unwrap();
                let mut i = 0;
                while i < shard.slots.len() {
                    if (now_unix - shard.slots[i].last_ts()) > IDLE_SECS {
                        let old = shard.slots[i];
                        let old_meta = if (old.flags & FLAG_HAS_META) != 0 {
                            shard.entry_meta.get(&(old.site_id, old.session_id)).cloned()
                        } else {
                            None
                        };
                        shard.remove_slot_at(i);
                        if old.is_dirty() {
                            dirty_evicted.push((old, old_meta));
                        }
                        removed += 1;
                    } else {
                        i += 1;
                    }
                }
                if shard.slots.is_empty() {
                    shard.slots.shrink_to(0);
                    shard.index.shrink_to(0);
                    shard.entry_meta.shrink_to(0);
                }
            }
            if !dirty_evicted.is_empty() {
                if let Some(w) = writer {
                    Interner::global().read_batch(|intern| {
                        for (old, meta) in dirty_evicted {
                            w.push_session_with(|buf| {
                                encode_session_copy_row(buf, &old, meta.as_ref(), &intern);
                            });
                        }
                    });
                }
            }
        }
        removed
    }
}

#[inline]
fn apply_to_existing(s: &mut CompactSession, ev: &IncomingEventAttrs) -> SessionOutcome {
    let delta = (ev.now_unix - s.start).clamp(i32::MIN as i64, i32::MAX as i64) as i32;
    if ev.is_engagement {
        // Engagement refreshes session timestamp in memory without triggering a DB session upsert.
        s.last_delta = delta;
        return SessionOutcome::Active(*s);
    }
    s.last_delta = delta;
    if ev.is_pageview {
        s.pageviews = s.pageviews.saturating_add(1);
        if s.entry_page.is_empty() {
            s.entry_page = ev.pathname;
        }
        if s.hostname.is_empty() {
            s.hostname = ev.hostname;
        }
        s.exit_page = ev.pathname;
        s.exit_hostname = ev.hostname;
    }
    s.events = s.events.saturating_add(1);
    if (s.flags & FLAG_IS_BOUNCE) != 0
        && (s.pageviews >= 2 || (ev.interactive && !ev.is_pageview))
    {
        s.flags &= !FLAG_IS_BOUNCE;
    }
    s.flags |= FLAG_DIRTY;
    SessionOutcome::Active(*s)
}

/// Encodes one `CompactSession` into `sessions_v2_raw` COPY TSV format (matching `SESSION_COLS`).
pub fn encode_session_copy_row(
    buf: &mut Vec<u8>,
    s: &CompactSession,
    meta: Option<&EntryMeta>,
    intern: &InternRead<'_>,
) {
    push_i64(buf, s.site_id);
    buf.push(b'\t');
    push_i64(buf, s.session_id);
    buf.push(b'\t');
    push_timestamp_unix(buf, s.start);
    buf.push(b'\t');
    push_timestamp_unix(buf, s.last_ts());
    buf.push(b'\t');
    push_i64(buf, s.user_id);
    buf.push(b'\t');
    push_i64(buf, s.duration());
    buf.push(b'\t');
    push_u32(buf, s.pageviews);
    buf.push(b'\t');
    push_u32(buf, s.events);
    buf.push(b'\t');
    push_i32(buf, s.city_geoname_id);
    buf.push(b'\t');
    buf.push(b'1'); // sign = 1
    buf.push(b'\t');
    buf.push(if s.is_bounce() { b'1' } else { b'0' }); // smallint is_bounce
    buf.push(b'\t');
    push_text(buf, intern.get(s.hostname));
    buf.push(b'\t');
    push_text(buf, intern.get(s.entry_page));
    buf.push(b'\t');
    push_text(buf, intern.get(s.exit_page));
    buf.push(b'\t');
    push_text(buf, intern.get(s.exit_hostname));
    buf.push(b'\t');
    push_text(buf, intern.get(s.referrer));
    buf.push(b'\t');
    push_text(buf, intern.get(s.referrer_source));
    buf.push(b'\t');
    push_text(buf, click_id_str(s.click_id));
    buf.push(b'\t');
    push_text(buf, intern.get(s.utm_medium));
    buf.push(b'\t');
    push_text(buf, intern.get(s.utm_source));
    buf.push(b'\t');
    push_text(buf, intern.get(s.utm_campaign));
    buf.push(b'\t');
    push_text(buf, intern.get(s.utm_content));
    buf.push(b'\t');
    push_text(buf, intern.get(s.utm_term));
    buf.push(b'\t');
    push_text(buf, intern.get(s.country_code));
    buf.push(b'\t');
    push_text(buf, intern.get(s.subdiv1));
    buf.push(b'\t');
    push_text(buf, intern.get(s.subdiv2));
    buf.push(b'\t');
    push_text(buf, screen_size_str(s.screen_size));
    buf.push(b'\t');
    push_text(buf, intern.get(s.os));
    buf.push(b'\t');
    push_text(buf, intern.get(s.os_ver));
    buf.push(b'\t');
    push_text(buf, intern.get(s.browser));
    buf.push(b'\t');
    push_text(buf, intern.get(s.browser_ver));
    buf.push(b'\t');
    push_text(buf, channel_str(s.channel));
    buf.push(b'\t');
    match meta {
        Some((k, v)) if !k.is_empty() => {
            push_nullable_text_array(buf, k);
            buf.push(b'\t');
            push_nullable_text_array(buf, v);
        }
        _ => {
            buf.extend_from_slice(b"\\N\t\\N");
        }
    }
    buf.push(b'\n');
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mk(site_id: i64, user_id: i64, now_unix: i64, path: &str, pv: bool, eng: bool) -> IncomingEventAttrs {
        let intern = Interner::global();
        IncomingEventAttrs {
            site_id,
            user_id,
            prev_user_id: None,
            now_unix,
            is_pageview: pv,
            is_engagement: eng,
            interactive: true,
            hostname: intern.intern("example.com"),
            pathname: intern.intern(path),
            referrer: Sym::EMPTY,
            referrer_source: intern.intern("Google"),
            click_id: 0,
            utm_medium: Sym::EMPTY,
            utm_source: Sym::EMPTY,
            utm_campaign: Sym::EMPTY,
            utm_content: Sym::EMPTY,
            utm_term: Sym::EMPTY,
            country_code: intern.intern("US"),
            subdiv1: Sym::EMPTY,
            subdiv2: Sym::EMPTY,
            city_geoname_id: 0,
            screen_size: 1,
            os: intern.intern("Mac"),
            os_ver: intern.intern("15.1"),
            browser: intern.intern("Chrome"),
            browser_ver: intern.intern("131.0"),
            channel: 11,
        }
    }

    #[test]
    fn session_lifecycle_and_size() {
        assert!(std::mem::size_of::<CompactSession>() <= 96);
        let store = SessionStore::new(1024);
        assert_eq!(store.len(), 0);

        // Engagement without session is dropped
        assert!(matches!(
            store.on_event(&mk(1, 42, 1000, "/", false, true), None, None),
            SessionOutcome::NoSessionForEngagement
        ));

        // First pageview -> bounce = true, pageviews = 1
        let SessionOutcome::Active(s1) =
            store.on_event(&mk(1, 42, 1000, "/", true, false), None, None)
        else {
            panic!("expected active");
        };
        assert!(s1.is_bounce());
        assert_eq!(s1.pageviews, 1);

        // Second pageview 60s later -> bounce = false, duration = 60, same session_id
        let SessionOutcome::Active(s2) =
            store.on_event(&mk(1, 42, 1060, "/pricing", true, false), None, None)
        else {
            panic!("expected active");
        };
        assert_eq!(s2.session_id, s1.session_id);
        assert!(!s2.is_bounce());
        assert_eq!(s2.duration(), 60);
        assert_eq!(s2.pageviews, 2);

        // Drain dirty emits ONE deduplicated COPY line
        let mut buf = Vec::new();
        assert_eq!(store.drain_dirty_into(&mut buf), 1);
        assert_eq!(store.drain_dirty_into(&mut buf), 0);

        // Idle eviction after 31 minutes clears shard completely
        assert_eq!(store.evict_idle(1060 + 31 * 60, None), 1);
        assert_eq!(store.len(), 0);
    }
}
