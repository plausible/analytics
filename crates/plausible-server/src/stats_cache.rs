//! Ultra-lean single-flight + stale-while-revalidate (SWR) stats cache.
//!
//! - Hard **1 MB** byte cap so cached dashboard responses never bloat RSS (and `evict_expired()`
//!   shrinks back to 0 bytes when idle).
//! - Single-flight deduplication: concurrent identical queries (including shared `total_visitors`
//!   across all 14 dashboard panels) execute ONCE against Postgres.
//! - Concurrency semaphore paces heavy Postgres queries cleanly without thrashing parallel workers.
//! - Mirrors `master`'s `STATS_CACHE_LIVE_TTL_MS`, `STATS_CACHE_PAST_TTL_MS`,
//!   `STATS_CACHE_STALE_TTL_MS`, and `STATS_QUERY_TIMEOUT_MS` env vars.

use std::collections::HashMap;
use std::future::Future;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use axum::body::Bytes;
use tokio::sync::{Notify, Semaphore};

const MAX_CACHE_BYTES: usize = 1024 * 1024; // 1 MB hard cap
const MAX_CACHE_ENTRIES: usize = 512;

#[derive(Clone, Copy)]
pub struct CacheConfig {
    pub live_ttl: Duration,
    pub past_ttl: Duration,
    pub stale_ttl: Duration,
    pub query_timeout: Duration,
    pub max_concurrent_queries: usize,
}

impl Default for CacheConfig {
    fn default() -> Self {
        let ms = |k: &str, d: u64| -> Duration {
            Duration::from_millis(
                std::env::var(k)
                    .ok()
                    .and_then(|v| v.parse().ok())
                    .unwrap_or(d),
            )
        };
        let conc = std::env::var("STATS_POOL_SIZE")
            .ok()
            .and_then(|v| v.parse::<usize>().ok())
            .unwrap_or(6)
            .clamp(2, 16);
        Self {
            live_ttl: ms("STATS_CACHE_LIVE_TTL_MS", 10_000),
            past_ttl: ms("STATS_CACHE_PAST_TTL_MS", 600_000),
            stale_ttl: ms("STATS_CACHE_STALE_TTL_MS", 900_000),
            query_timeout: ms("STATS_QUERY_TIMEOUT_MS", 60_000),
            max_concurrent_queries: conc,
        }
    }
}

struct Entry {
    value: Bytes,
    inserted: Instant,
    fresh_for: Duration,
    stale_until: Duration,
    last_hit: Instant,
    refreshing: bool,
}

#[derive(Default)]
struct Store {
    entries: HashMap<String, Entry>,
    total_bytes: usize,
    inflight: HashMap<String, Arc<Inflight>>,
}

struct Inflight {
    notify: Notify,
    result: Mutex<Option<Result<Bytes, String>>>,
}

impl Store {
    fn evict_if_needed(&mut self, incoming: usize) {
        while (self.total_bytes + incoming > MAX_CACHE_BYTES
            || self.entries.len() >= MAX_CACHE_ENTRIES)
            && !self.entries.is_empty()
        {
            // Evict least-recently-hit entry.
            let Some(victim) = self
                .entries
                .iter()
                .min_by_key(|(_, e)| e.last_hit)
                .map(|(k, _)| k.clone())
            else {
                break;
            };
            if let Some(old) = self.entries.remove(&victim) {
                self.total_bytes = self
                    .total_bytes
                    .saturating_sub(victim.len() + old.value.len());
            }
        }
    }

    fn insert(&mut self, key: String, value: Bytes, fresh_for: Duration, stale_ttl: Duration) {
        let sz = key.len() + value.len();
        if sz > MAX_CACHE_BYTES / 2 {
            return;
        }
        if let Some(old) = self.entries.remove(&key) {
            self.total_bytes = self
                .total_bytes
                .saturating_sub(key.len() + old.value.len());
        }
        self.evict_if_needed(sz);
        let now = Instant::now();
        self.total_bytes += sz;
        self.entries.insert(
            key,
            Entry {
                value,
                inserted: now,
                fresh_for,
                stale_until: fresh_for + stale_ttl,
                last_hit: now,
                refreshing: false,
            },
        );
    }
}

pub struct StatsCache {
    cfg: CacheConfig,
    store: Mutex<Store>,
    sem: Arc<Semaphore>,
}

impl StatsCache {
    pub fn new(cfg: CacheConfig) -> Arc<Self> {
        Arc::new(Self {
            sem: Arc::new(Semaphore::new(cfg.max_concurrent_queries)),
            cfg,
            store: Mutex::new(Store::default()),
        })
    }

    pub fn query_timeout(&self) -> Duration {
        self.cfg.query_timeout
    }

    /// Clears all cached entries and shrinks storage back to 0 bytes.
    pub fn clear(&self) {
        let mut st = self.store.lock().unwrap();
        st.entries.clear();
        st.entries.shrink_to(0);
        st.total_bytes = 0;
    }

    /// Evicts expired entries and shrinks when empty (called on background tick).
    pub fn evict_expired(&self) {
        let mut st = self.store.lock().unwrap();
        if st.entries.is_empty() {
            return;
        }
        let now = Instant::now();
        let expired: Vec<String> = st
            .entries
            .iter()
            .filter(|(_, e)| now.duration_since(e.inserted) >= e.stale_until)
            .map(|(k, _)| k.clone())
            .collect();
        for k in expired {
            if let Some(old) = st.entries.remove(&k) {
                st.total_bytes = st.total_bytes.saturating_sub(k.len() + old.value.len());
            }
        }
        if st.entries.is_empty() {
            st.entries.shrink_to(0);
            st.inflight.shrink_to(0);
            st.total_bytes = 0;
        }
    }

    /// Fetches `key` from cache (fresh or SWR), coalescing concurrent cold misses into one DB query.
    pub async fn get_or_compute<F, Fut>(
        self: &Arc<Self>,
        key: String,
        includes_today: bool,
        allow_stale: bool,
        compute: F,
    ) -> Result<Bytes, String>
    where
        F: FnOnce() -> Fut + Send + 'static,
        Fut: Future<Output = Result<Bytes, String>> + Send + 'static,
    {
        let fresh_for = if includes_today {
            self.cfg.live_ttl
        } else {
            self.cfg.past_ttl
        };
        let stale_ttl = if allow_stale {
            self.cfg.stale_ttl
        } else {
            Duration::ZERO
        };

        let mut wait_on: Option<Arc<Inflight>> = None;
        let mut trigger_bg_refresh = false;
        let mut stale_value: Option<Bytes> = None;

        {
            let mut st = self.store.lock().unwrap();
            let now = Instant::now();
            if let Some(entry) = st.entries.get_mut(&key) {
                let age = now.duration_since(entry.inserted);
                if age < entry.fresh_for {
                    entry.last_hit = now;
                    return Ok(entry.value.clone());
                }
                if age < entry.stale_until {
                    entry.last_hit = now;
                    stale_value = Some(entry.value.clone());
                    if !entry.refreshing {
                        entry.refreshing = true;
                        trigger_bg_refresh = true;
                    }
                }
            }
            if stale_value.is_none() {
                if let Some(inf) = st.inflight.get(&key) {
                    wait_on = Some(inf.clone());
                } else {
                    let inf = Arc::new(Inflight {
                        notify: Notify::new(),
                        result: Mutex::new(None),
                    });
                    st.inflight.insert(key.clone(), inf);
                }
            }
        }

        if let Some(val) = stale_value {
            if trigger_bg_refresh {
                let this = self.clone();
                let k = key;
                tokio::spawn(async move {
                    let permit = this.sem.clone().acquire_owned().await.ok();
                    let res = tokio::time::timeout(this.cfg.query_timeout, compute()).await;
                    drop(permit);
                    let mut st = this.store.lock().unwrap();
                    match res {
                        Ok(Ok(bytes)) => st.insert(k, bytes, fresh_for, stale_ttl),
                        _ => {
                            if let Some(e) = st.entries.get_mut(&k) {
                                e.refreshing = false;
                            }
                        }
                    }
                });
            }
            return Ok(val);
        }

        if let Some(inf) = wait_on {
            loop {
                let notified = inf.notify.notified();
                if let Some(res) = inf.result.lock().unwrap().clone() {
                    return res;
                }
                notified.await;
            }
        }

        // We are the single-flight runner for `key`.
        let permit = self
            .sem
            .clone()
            .acquire_owned()
            .await
            .map_err(|_| "stats queue closed".to_string())?;
        let res = match tokio::time::timeout(self.cfg.query_timeout, compute()).await {
            Ok(r) => r,
            Err(_) => Err("Stats query timed out".to_string()),
        };
        drop(permit);

        let inf = {
            let mut st = self.store.lock().unwrap();
            if let Ok(ref bytes) = res {
                st.insert(key.clone(), bytes.clone(), fresh_for, stale_ttl);
            }
            st.inflight.remove(&key)
        };
        if let Some(inf) = inf {
            *inf.result.lock().unwrap() = Some(res.clone());
            inf.notify.notify_waiters();
        }
        res
    }

    /// Cached single-flight helper for shared `total_visitors` across all panels of a dashboard load!
    pub async fn shared_total_visitors<F, Fut>(
        self: &Arc<Self>,
        key: String,
        includes_today: bool,
        allow_stale: bool,
        compute: F,
    ) -> Result<i64, String>
    where
        F: FnOnce() -> Fut + Send + 'static,
        Fut: Future<Output = Result<i64, String>> + Send + 'static,
    {
        let bytes = self
            .get_or_compute(key, includes_today, allow_stale, move || async move {
                let n = compute().await?;
                Ok(Bytes::from(n.to_string()))
            })
            .await?;
        let s = std::str::from_utf8(&bytes).unwrap_or("0");
        Ok(s.parse::<i64>().unwrap_or(0))
    }
}
