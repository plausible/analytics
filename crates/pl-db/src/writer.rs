//! Direct-to-COPY double-buffered byte writer for `events_v2_raw` and `sessions_v2_raw`.
//!
//! Zero intermediate `Box<Event>` / `Box<Session>` heap allocations: ingestion writes COPY TSV
//! rows directly into compact reusable byte buffers, swapped in nanoseconds on flush and
//! shrunk back to 0 bytes when idle so RSS immediately returns to baseline.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use sqlx::PgPool;
use tokio::sync::Notify;

pub const EVENT_COLS: &str = "\
site_id, timestamp, user_id, session_id, city_geoname_id, engagement_time, scroll_depth, \
name, hostname, pathname, referrer, referrer_source, click_id_param, utm_medium, utm_source, \
utm_campaign, utm_content, utm_term, country_code, subdivision1_code, subdivision2_code, \
screen_size, operating_system, operating_system_version, browser, browser_version, \
acquisition_channel, \"meta.key\", \"meta.value\"";

pub const SESSION_COLS: &str = "\
site_id, session_id, start, timestamp, user_id, duration, pageviews, events, \
city_geoname_id, sign, is_bounce, hostname, entry_page, exit_page, exit_page_hostname, \
referrer, referrer_source, click_id_param, utm_medium, utm_source, utm_campaign, \
utm_content, utm_term, country_code, subdivision1_code, subdivision2_code, screen_size, \
operating_system, operating_system_version, browser, browser_version, acquisition_channel, \
\"entry_meta.key\", \"entry_meta.value\"";

#[derive(Default)]
pub struct WriterStats {
    pub dropped: AtomicU64,
    pub written_events: AtomicU64,
    pub flush_errors: AtomicU64,
}

pub struct WriterConfig {
    pub max_batch_rows: usize,
    pub max_buffer_bytes: usize,
    pub flush_every: Duration,
}

impl Default for WriterConfig {
    fn default() -> Self {
        let flush_ms: u64 = std::env::var("INGEST_FLUSH_INTERVAL_MS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(2000);
        let max_rows: usize = std::env::var("INGEST_MAX_BUFFER_ROWS")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(10_000);
        Self {
            max_batch_rows: max_rows.clamp(100, 50_000),
            max_buffer_bytes: 4 * 1024 * 1024, // Hard 4 MB cap prevents OOM under Postgres stall
            flush_every: Duration::from_millis(flush_ms.clamp(100, 30_000)),
        }
    }
}

#[derive(Default)]
struct Staging {
    events_buf: Vec<u8>,
    events_rows: usize,
    sessions_buf: Vec<u8>,
    sessions_rows: usize,
    places: Vec<(String, String, String)>,
}

/// Callback invoked right before each flush to serialize dirty sessions from `SessionStore`
/// directly into the session COPY buffer (deduplicating multiple events per session!).
pub type SessionDrainFn = Arc<dyn Fn(&mut Vec<u8>) -> usize + Send + Sync>;

struct Inner {
    staging: Mutex<Staging>,
    notify: Notify,
    closed: AtomicBool,
    max_batch_rows: usize,
    max_buffer_bytes: usize,
    session_drain: Mutex<Option<SessionDrainFn>>,
    stats: Arc<WriterStats>,
}

#[derive(Clone)]
pub struct WriterHandle {
    inner: Arc<Inner>,
    pub stats: Arc<WriterStats>,
}

impl WriterHandle {
    /// Registers the callback that sweeps dirty sessions from `SessionStore` into the COPY buffer.
    pub fn set_session_drain(&self, f: SessionDrainFn) {
        *self.inner.session_drain.lock().unwrap() = Some(f);
    }

    /// Formats one `events_v2_raw` COPY TSV row directly into the staging buffer.
    /// Drops the event (and increments `dropped`) only if the hard byte cap is reached.
    #[inline]
    pub fn push_event_with(&self, f: impl FnOnce(&mut Vec<u8>)) -> bool {
        let should_notify = {
            let mut st = self.inner.staging.lock().unwrap();
            if st.events_buf.len() >= self.inner.max_buffer_bytes {
                self.stats.dropped.fetch_add(1, Ordering::Relaxed);
                return false;
            }
            f(&mut st.events_buf);
            st.events_rows += 1;
            st.events_rows >= self.inner.max_batch_rows
        };
        if should_notify {
            self.inner.notify.notify_one();
        }
        true
    }

    /// Formats one `sessions_v2_raw` COPY TSV row directly (e.g. when a dirty session is evicted
    /// from the slab before the periodic sweep runs).
    #[inline]
    pub fn push_session_with(&self, f: impl FnOnce(&mut Vec<u8>)) {
        let mut st = self.inner.staging.lock().unwrap();
        if st.sessions_buf.len() < self.inner.max_buffer_bytes {
            f(&mut st.sessions_buf);
            st.sessions_rows += 1;
        }
    }

    /// Queues an unknown GeoIP location name to upsert into `location_data`.
    pub fn push_place(&self, loc_type: &str, id: String, name: String) {
        let mut st = self.inner.staging.lock().unwrap();
        if st.places.len() < 1024 {
            st.places.push((loc_type.to_string(), id, name));
        }
    }

    /// Triggers an immediate flush without closing the writer.
    pub fn trigger_flush(&self) {
        self.inner.notify.notify_one();
    }

    /// Signals graceful shutdown (flushes remaining buffered data and ends the task).
    pub fn close(&self) {
        self.inner.closed.store(true, Ordering::Release);
        self.inner.notify.notify_one();
    }
}

/// Spawns the background COPY flusher. Call `writer.close()` and await `JoinHandle` on shutdown.
pub fn spawn(pool: PgPool, cfg: WriterConfig) -> (WriterHandle, tokio::task::JoinHandle<()>) {
    let stats = Arc::new(WriterStats::default());
    let inner = Arc::new(Inner {
        staging: Mutex::new(Staging::default()),
        notify: Notify::new(),
        closed: AtomicBool::new(false),
        max_batch_rows: cfg.max_batch_rows,
        max_buffer_bytes: cfg.max_buffer_bytes,
        session_drain: Mutex::new(None),
        stats: stats.clone(),
    });
    let handle = WriterHandle {
        inner: inner.clone(),
        stats,
    };
    let flush_every = cfg.flush_every;
    let join = tokio::spawn(async move {
        let mut ev_work = Vec::<u8>::new();
        let mut sess_work = Vec::<u8>::new();
        let mut places_work = Vec::<(String, String, String)>::new();
        let mut idle_ticks: u32 = 0;

        loop {
            let _ = tokio::time::timeout(flush_every, inner.notify.notified()).await;
            let closing = inner.closed.load(Ordering::Acquire);

            let (ev_rows, mut sess_rows) = {
                let mut st = inner.staging.lock().unwrap();
                std::mem::swap(&mut ev_work, &mut st.events_buf);
                std::mem::swap(&mut sess_work, &mut st.sessions_buf);
                std::mem::swap(&mut places_work, &mut st.places);
                let er = st.events_rows;
                let sr = st.sessions_rows;
                st.events_rows = 0;
                st.sessions_rows = 0;
                (er, sr)
            };

            // Sweep dirty sessions straight into sess_work
            if let Some(drain) = inner.session_drain.lock().unwrap().as_ref().cloned() {
                sess_rows += drain(&mut sess_work);
            }

            let had_work = !ev_work.is_empty() || !sess_work.is_empty() || !places_work.is_empty();
            if had_work {
                idle_ticks = 0;
                flush_all(
                    &pool,
                    &mut ev_work,
                    ev_rows,
                    &mut sess_work,
                    sess_rows,
                    &mut places_work,
                    &inner.stats,
                )
                .await;
            } else {
                idle_ticks = idle_ticks.saturating_add(1);
                // After 2 quiet ticks, release staging + work buffer allocations back to OS!
                if idle_ticks == 2 {
                    ev_work.clear();
                    ev_work.shrink_to(0);
                    sess_work.clear();
                    sess_work.shrink_to(0);
                    places_work.clear();
                    places_work.shrink_to(0);
                    let mut st = inner.staging.lock().unwrap();
                    if st.events_buf.is_empty() {
                        st.events_buf.shrink_to(0);
                    }
                    if st.sessions_buf.is_empty() {
                        st.sessions_buf.shrink_to(0);
                    }
                    if st.places.is_empty() {
                        st.places.shrink_to(0);
                    }
                }
            }

            if closing {
                break;
            }
        }
    });
    (handle, join)
}

async fn flush_all(
    pool: &PgPool,
    ev_buf: &mut Vec<u8>,
    ev_rows: usize,
    sess_buf: &mut Vec<u8>,
    sess_rows: usize,
    places: &mut Vec<(String, String, String)>,
    stats: &WriterStats,
) {
    if !ev_buf.is_empty() {
        let mut res = copy_events(pool, ev_buf).await;
        if res.is_err() {
            // Partition might be missing for a new month; ensure partitions and retry once.
            let _ = crate::ensure_partitions(pool, 3).await;
            res = copy_events(pool, ev_buf).await;
        }
        match res {
            Ok(_) => {
                stats
                    .written_events
                    .fetch_add(ev_rows as u64, Ordering::Relaxed);
            }
            Err(e) => {
                stats.flush_errors.fetch_add(1, Ordering::Relaxed);
                tracing::error!(error = %e, rows = ev_rows, "events_v2_raw COPY failed");
            }
        }
        ev_buf.clear();
    }

    if !sess_buf.is_empty() {
        let mut res = upsert_sessions(pool, sess_buf).await;
        if res.is_err() {
            let _ = crate::ensure_partitions(pool, 3).await;
            res = upsert_sessions(pool, sess_buf).await;
        }
        if let Err(e) = res {
            stats.flush_errors.fetch_add(1, Ordering::Relaxed);
            tracing::error!(error = %e, rows = sess_rows, "sessions_v2_raw upsert failed");
        }
        sess_buf.clear();
    }

    if !places.is_empty() {
        for (loc_type, id, name) in places.drain(..) {
            let _ = sqlx::query(
                "INSERT INTO location_data (type, id, name) VALUES ($1, $2, $3)
                 ON CONFLICT (type, id) DO NOTHING",
            )
            .bind(loc_type)
            .bind(id)
            .bind(name)
            .execute(pool)
            .await;
        }
    }
}

async fn copy_events(pool: &PgPool, data: &[u8]) -> anyhow::Result<u64> {
    let mut conn = pool.acquire().await?;
    let mut copy = conn
        .copy_in_raw(&format!("COPY events_v2_raw ({EVENT_COLS}) FROM STDIN"))
        .await?;
    copy.send(data).await?;
    let n = copy.finish().await?;
    Ok(n)
}

const SESSION_UPSERT_SQL: &str = "\
INSERT INTO sessions_v2_raw AS s (
  site_id, session_id, start, timestamp, user_id, duration, pageviews, events,
  city_geoname_id, sign, is_bounce, hostname, entry_page, exit_page, exit_page_hostname,
  referrer, referrer_source, click_id_param, utm_medium, utm_source, utm_campaign,
  utm_content, utm_term, country_code, subdivision1_code, subdivision2_code, screen_size,
  operating_system, operating_system_version, browser, browser_version, acquisition_channel,
  \"entry_meta.key\", \"entry_meta.value\"
)
SELECT DISTINCT ON (site_id, session_id, start)
  site_id, session_id, start, timestamp, user_id, duration, pageviews, events,
  city_geoname_id, sign, is_bounce, hostname, entry_page, exit_page, exit_page_hostname,
  referrer, referrer_source, click_id_param, utm_medium, utm_source, utm_campaign,
  utm_content, utm_term, country_code, subdivision1_code, subdivision2_code, screen_size,
  operating_system, operating_system_version, browser, browser_version, acquisition_channel,
  \"entry_meta.key\", \"entry_meta.value\"
FROM sessions_v2_staging
ORDER BY site_id, session_id, start, events DESC
ON CONFLICT (site_id, session_id, start) DO UPDATE SET
  timestamp = EXCLUDED.timestamp,
  duration = EXCLUDED.duration,
  pageviews = EXCLUDED.pageviews,
  events = EXCLUDED.events,
  is_bounce = EXCLUDED.is_bounce,
  hostname = CASE WHEN s.hostname = '' THEN EXCLUDED.hostname ELSE s.hostname END,
  entry_page = CASE WHEN s.entry_page = '' THEN EXCLUDED.entry_page ELSE s.entry_page END,
  exit_page = EXCLUDED.exit_page,
  exit_page_hostname = EXCLUDED.exit_page_hostname
WHERE s.events <= EXCLUDED.events";

async fn upsert_sessions(pool: &PgPool, data: &[u8]) -> anyhow::Result<()> {
    let mut tx = pool.begin().await?;
    sqlx::query(
        "CREATE TEMP TABLE IF NOT EXISTS sessions_v2_staging
         (LIKE sessions_v2_raw INCLUDING DEFAULTS) ON COMMIT DELETE ROWS",
    )
    .execute(&mut *tx)
    .await?;
    let mut copy = tx
        .copy_in_raw(&format!("COPY sessions_v2_staging ({SESSION_COLS}) FROM STDIN"))
        .await?;
    copy.send(data).await?;
    copy.finish().await?;
    sqlx::query(SESSION_UPSERT_SQL).execute(&mut *tx).await?;
    tx.commit().await?;
    Ok(())
}
