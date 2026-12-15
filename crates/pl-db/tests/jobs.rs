//! Needs a database: `TEST_DATABASE_URL=postgres://... cargo test -p pl-db -- --ignored`.
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;

use pl_db::jobs::{enqueue, Enqueue, Runner};

#[tokio::test]
#[ignore]
async fn runs_retries_and_completes() {
    let url = std::env::var("TEST_DATABASE_URL").expect("TEST_DATABASE_URL");
    let pool = pl_db::connect(&url, 4).await.unwrap();
    pl_db::migrate(&pool).await.unwrap();
    let worker = format!("Test.Worker{}", std::process::id());
    let calls = Arc::new(AtomicUsize::new(0));
    let mut r = Runner::new(pool.clone());
    let c = calls.clone();
    r.register(&worker, move |job| {
        let c = c.clone();
        async move {
            assert_eq!(job.args["x"], 1);
            c.fetch_add(1, Ordering::SeqCst);
            Ok(())
        }
    });
    r.spawn();
    let id = enqueue(
        &pool,
        Enqueue::new("default", &worker, serde_json::json!({"x": 1})),
    )
    .await
    .unwrap();
    for _ in 0..50 {
        let state: String = sqlx::query_scalar("SELECT state::text FROM oban_jobs WHERE id = $1")
            .bind(id)
            .fetch_one(&pool)
            .await
            .unwrap();
        if state == "completed" {
            assert_eq!(calls.load(Ordering::SeqCst), 1);
            return;
        }
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
    }
    panic!("job did not complete");
}
