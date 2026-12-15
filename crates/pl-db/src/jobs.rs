//! Background jobs on CE's own `oban_jobs` table, so jobs survive restarts and a CE database
//! keeps its queue. Workers use CE's worker names (e.g. "Plausible.Workers.ExportAnalytics")
//! and args, so a job enqueued by either side means the same thing.
//!
//! ```ignore
//! pl_db::jobs::enqueue(&pool, Enqueue::new("analytics_exports", "Plausible.Workers.ExportAnalytics", args)).await?;
//!
//! let mut runner = pl_db::jobs::Runner::new(pool.clone());
//! runner.register("Plausible.Workers.ExportAnalytics", |job: Job| async move { /* ... */ Ok(()) });
//! runner.spawn();
//! ```
//!
//! Claiming uses `FOR UPDATE SKIP LOCKED`, so several servers can share one database.
//! A failed job is retried with Oban's backoff (15 s + attempt^4 s, plus jitter) until
//! `max_attempts`, then discarded. Jobs left `executing` by a crash are rescued after 30 min.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;
use std::time::Duration;

use serde_json::Value;
use sqlx::PgPool;
use time::OffsetDateTime;
use tokio::sync::Semaphore;

pub const JOBS_CHANNEL: &str = "plausible_jobs";

#[derive(Debug, Clone)]
pub struct Job {
    pub id: i64,
    pub queue: String,
    pub worker: String,
    pub args: Value,
    pub attempt: i32,
    pub max_attempts: i32,
}

pub struct Enqueue {
    pub queue: String,
    pub worker: String,
    pub args: Value,
    pub max_attempts: i32,
    pub scheduled_at: Option<OffsetDateTime>,
    pub priority: i32,
    /// When set, no new job is inserted if an unfinished job of this worker has equal args
    /// (Oban's `unique` option, simplified).
    pub unique: bool,
}

impl Enqueue {
    pub fn new(queue: &str, worker: &str, args: Value) -> Self {
        Self {
            queue: queue.into(),
            worker: worker.into(),
            args,
            max_attempts: 20,
            scheduled_at: None,
            priority: 0,
            unique: false,
        }
    }
    pub fn max_attempts(mut self, n: i32) -> Self {
        self.max_attempts = n;
        self
    }
    pub fn at(mut self, t: OffsetDateTime) -> Self {
        self.scheduled_at = Some(t);
        self
    }
    pub fn unique(mut self) -> Self {
        self.unique = true;
        self
    }
}

/// Inserts a job and wakes runners. Returns the job id, or the existing id for a unique job.
pub async fn enqueue(pool: &PgPool, e: Enqueue) -> anyhow::Result<i64> {
    if e.unique {
        let existing: Option<i64> = sqlx::query_scalar(
            "SELECT id FROM oban_jobs WHERE worker = $1 AND args = $2
             AND state IN ('available','scheduled','executing','retryable') LIMIT 1",
        )
        .bind(&e.worker)
        .bind(&e.args)
        .fetch_optional(pool)
        .await?;
        if let Some(id) = existing {
            return Ok(id);
        }
    }
    let scheduled = e.scheduled_at.map(|t| {
        let t = t.to_offset(time::UtcOffset::UTC);
        time::PrimitiveDateTime::new(t.date(), t.time())
    });
    let id: i64 = sqlx::query_scalar(
        "INSERT INTO oban_jobs (state, queue, worker, args, max_attempts, priority, scheduled_at)
         VALUES (CASE WHEN $6::timestamp IS NULL OR $6 <= now() AT TIME ZONE 'UTC'
                      THEN 'available' ELSE 'scheduled' END::oban_job_state,
                 $1, $2, $3, $4, $5, COALESCE($6, now() AT TIME ZONE 'UTC'))
         RETURNING id",
    )
    .bind(&e.queue)
    .bind(&e.worker)
    .bind(&e.args)
    .bind(e.max_attempts)
    .bind(e.priority)
    .bind(scheduled)
    .fetch_one(pool)
    .await?;
    let _ = sqlx::query("SELECT pg_notify($1, $2)")
        .bind(JOBS_CHANNEL)
        .bind(&e.queue)
        .execute(pool)
        .await;
    Ok(id)
}

type BoxFut = Pin<Box<dyn Future<Output = anyhow::Result<()>> + Send>>;
type Handler = Arc<dyn Fn(Job) -> BoxFut + Send + Sync>;

pub struct Runner {
    pool: PgPool,
    handlers: HashMap<String, Handler>,
    concurrency: usize,
}

impl Runner {
    pub fn new(pool: PgPool) -> Self {
        Self {
            pool,
            handlers: HashMap::new(),
            concurrency: 2,
        }
    }

    /// Jobs running at once across all workers. Default 2 keeps memory flat.
    pub fn concurrency(mut self, n: usize) -> Self {
        self.concurrency = n.max(1);
        self
    }

    pub fn register<F, Fut>(&mut self, worker: &str, f: F) -> &mut Self
    where
        F: Fn(Job) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = anyhow::Result<()>> + Send + 'static,
    {
        self.handlers
            .insert(worker.into(), Arc::new(move |j| Box::pin(f(j)) as BoxFut));
        self
    }

    pub fn spawn(self) -> tokio::task::JoinHandle<()> {
        tokio::spawn(self.run())
    }

    async fn run(self) {
        let workers: Vec<String> = self.handlers.keys().cloned().collect();
        if workers.is_empty() {
            return;
        }
        let handlers = Arc::new(self.handlers);
        let sem = Arc::new(Semaphore::new(self.concurrency));
        let notify = Arc::new(tokio::sync::Notify::new());
        {
            let pool = self.pool.clone();
            let notify = notify.clone();
            tokio::spawn(async move {
                loop {
                    if let Ok(mut l) = sqlx::postgres::PgListener::connect_with(&pool).await {
                        if l.listen(JOBS_CHANNEL).await.is_ok() {
                            while l.recv().await.is_ok() {
                                notify.notify_one();
                            }
                        }
                    }
                    tokio::time::sleep(Duration::from_secs(5)).await;
                }
            });
        }
        let mut last_rescue = std::time::Instant::now() - Duration::from_secs(3600);
        loop {
            if last_rescue.elapsed() > Duration::from_secs(300) {
                last_rescue = std::time::Instant::now();
                if let Err(e) = rescue_and_promote(&self.pool).await {
                    tracing::warn!(error = %e, "job rescue failed");
                }
            }
            let permit = sem.clone().acquire_owned().await.expect("semaphore closed");
            match claim(&self.pool, &workers).await {
                Ok(Some(job)) => {
                    let pool = self.pool.clone();
                    let h = handlers[&job.worker].clone();
                    tokio::spawn(async move {
                        let id = job.id;
                        let worker = job.worker.clone();
                        let (attempt, max) = (job.attempt, job.max_attempts);
                        let res = tokio::spawn(h(job)).await;
                        let res = match res {
                            Ok(r) => r,
                            Err(e) => Err(anyhow::anyhow!("job panicked: {e}")),
                        };
                        if let Err(e) = &res {
                            tracing::warn!(id, %worker, attempt, error = %e, "job failed");
                        }
                        if let Err(e) = finish(&pool, id, attempt, max, res).await {
                            tracing::error!(id, error = %e, "could not record job result");
                        }
                        drop(permit);
                    });
                }
                Ok(None) => {
                    drop(permit);
                    let _ = tokio::time::timeout(Duration::from_secs(60), notify.notified()).await;
                }
                Err(e) => {
                    drop(permit);
                    tracing::warn!(error = %e, "job claim failed");
                    tokio::time::sleep(Duration::from_secs(30)).await;
                }
            }
        }
    }
}

async fn claim(pool: &PgPool, workers: &[String]) -> anyhow::Result<Option<Job>> {
    let row: Option<(i64, String, String, Value, i32, i32)> = sqlx::query_as(
        "UPDATE oban_jobs SET state = 'executing', attempt = attempt + 1,
           attempted_at = now() AT TIME ZONE 'UTC', attempted_by = ARRAY['plausible-rs']
         WHERE id = (
           SELECT id FROM oban_jobs
           WHERE state IN ('available','scheduled','retryable')
             AND scheduled_at <= now() AT TIME ZONE 'UTC' AND worker = ANY($1)
           ORDER BY priority, scheduled_at, id LIMIT 1 FOR UPDATE SKIP LOCKED)
         RETURNING id, queue, worker, args, attempt, max_attempts",
    )
    .bind(workers)
    .fetch_optional(pool)
    .await?;
    Ok(
        row.map(|(id, queue, worker, args, attempt, max_attempts)| Job {
            id,
            queue,
            worker,
            args,
            attempt,
            max_attempts,
        }),
    )
}

/// Oban's default backoff: 15 + attempt^4 seconds, with up to 10% jitter.
pub fn backoff_secs(attempt: i32) -> i64 {
    let base = 15 + (attempt.max(1) as i64).pow(4);
    base + (rand_jitter() * base as f64 * 0.1) as i64
}

fn rand_jitter() -> f64 {
    let n = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0);
    (n % 1000) as f64 / 1000.0
}

async fn finish(
    pool: &PgPool,
    id: i64,
    attempt: i32,
    max: i32,
    res: anyhow::Result<()>,
) -> anyhow::Result<()> {
    match res {
        Ok(()) => {
            sqlx::query(
                "UPDATE oban_jobs SET state = 'completed', completed_at = now() AT TIME ZONE 'UTC'
                 WHERE id = $1",
            )
            .bind(id)
            .execute(pool)
            .await?;
        }
        Err(e) => {
            let err = serde_json::json!({
                "at": OffsetDateTime::now_utc().unix_timestamp(),
                "attempt": attempt,
                "error": format!("{e:#}"),
            });
            let discard = attempt >= max;
            sqlx::query(
                "UPDATE oban_jobs SET errors = array_append(errors, $2),
                   state = CASE WHEN $3 THEN 'discarded' ELSE 'retryable' END::oban_job_state,
                   discarded_at = CASE WHEN $3 THEN now() AT TIME ZONE 'UTC' END,
                   scheduled_at = now() AT TIME ZONE 'UTC' + make_interval(secs => $4)
                 WHERE id = $1",
            )
            .bind(id)
            .bind(err)
            .bind(discard)
            .bind(backoff_secs(attempt) as f64)
            .execute(pool)
            .await?;
        }
    }
    Ok(())
}

/// Puts jobs stuck in `executing` for 30 min (crashed node) back in the queue.
async fn rescue_and_promote(pool: &PgPool) -> anyhow::Result<()> {
    sqlx::query(
        "UPDATE oban_jobs SET state = 'available'
         WHERE state = 'executing' AND attempted_at < now() AT TIME ZONE 'UTC' - interval '30 minutes'",
    )
    .execute(pool)
    .await?;
    Ok(())
}

/// Long jobs (imports, exports) call this every few minutes so they are not rescued as crashed.
pub async fn heartbeat(pool: &PgPool, id: i64) -> anyhow::Result<()> {
    sqlx::query("UPDATE oban_jobs SET attempted_at = now() AT TIME ZONE 'UTC' WHERE id = $1")
        .bind(id)
        .execute(pool)
        .await?;
    Ok(())
}
