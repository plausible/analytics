//! CE's scheduled work: weekly/monthly email reports (ScheduleEmailReports + SendEmailReport),
//! traffic spike/drop notifications (TrafficChangeNotifier), and cleanup of expired sessions
//! and invitations (CleanUserSessions, CleanInvitations). Runs from the server's background
//! tick; an advisory lock keeps it to one server at a time.

use axum::extract::{Path, Query, State};
use axum::response::{Html, IntoResponse, Response};
use pl_db::sqlx::{self, PgPool};
use pl_stats::query::Metric;
use serde::Deserialize;
use serde_json::{json, Value};
use time::{Date, Duration};

use crate::api::AppState;

pub const SEND_REPORT_WORKER: &str = "Plausible.Workers.SendEmailReport";
const CRON_LOCK: i64 = 4243;

pub struct Cron {
    last_reports: Option<std::time::Instant>,
    last_traffic: Option<std::time::Instant>,
    last_cleanup: Option<std::time::Instant>,
}

impl Cron {
    pub fn new() -> Self {
        Self {
            last_reports: None,
            last_traffic: None,
            last_cleanup: None,
        }
    }

    pub async fn tick(&mut self, st: &AppState) {
        let due = |t: &Option<std::time::Instant>, secs: u64| {
            t.is_none_or(|t| t.elapsed().as_secs() >= secs)
        };
        let (r, t, c) = (
            due(&self.last_reports, 600),
            due(&self.last_traffic, 900),
            due(&self.last_cleanup, 3600),
        );
        if !(r || t || c) {
            return;
        }
        let Ok(mut conn) = st.pool.acquire().await else {
            return;
        };
        let locked: bool = sqlx::query_scalar("SELECT pg_try_advisory_lock($1)")
            .bind(CRON_LOCK)
            .fetch_one(&mut *conn)
            .await
            .unwrap_or(false);
        if !locked {
            return;
        }
        if r {
            self.last_reports = Some(std::time::Instant::now());
            if let Err(e) = schedule_email_reports(&st.pool).await {
                tracing::warn!(error = %e, "scheduling email reports failed");
            }
        }
        if t {
            self.last_traffic = Some(std::time::Instant::now());
            if let Err(e) = traffic_change_notifier(st).await {
                tracing::warn!(error = %e, "traffic notifications failed");
            }
        }
        if c {
            self.last_cleanup = Some(std::time::Instant::now());
            if let Err(e) = cleanup(&st.pool).await {
                tracing::warn!(error = %e, "cleanup failed");
            }
        }
        let _ = sqlx::query("SELECT pg_advisory_unlock($1)")
            .bind(CRON_LOCK)
            .execute(&mut *conn)
            .await;
    }
}

/// CE ScheduleEmailReports: one pending SendEmailReport job per site and interval, at
/// Monday 9:00 (weekly) or the 1st 9:00 (monthly) in the site's timezone.
async fn schedule_email_reports(pool: &PgPool) -> anyhow::Result<()> {
    for (interval, table) in [("weekly", "weekly_reports"), ("monthly", "monthly_reports")] {
        let sites: Vec<(i64, String)> = sqlx::query_as(&format!(
            "SELECT s.id, s.timezone FROM sites s JOIN teams t ON t.id = s.team_id JOIN {table} r ON r.site_id = s.id
             WHERE NOT t.locked AND NOT EXISTS (
               SELECT 1 FROM oban_jobs j WHERE j.worker = $1 AND j.args ->> 'interval' = $2
                 AND (j.args ->> 'site_id')::bigint = s.id AND j.state NOT IN ('completed', 'discarded', 'cancelled'))"
        ))
        .bind(SEND_REPORT_WORKER)
        .bind(interval)
        .fetch_all(pool)
        .await?;
        for (site_id, tz) in sites {
            // Next local 9:00 on Monday / the 1st, computed in Postgres for the IANA zone.
            let next: time::PrimitiveDateTime = sqlx::query_scalar(if interval == "weekly" {
                "SELECT ((date_trunc('week', now() AT TIME ZONE $1) + interval '1 week' + interval '9 hours') AT TIME ZONE $1) AT TIME ZONE 'UTC'"
            } else {
                "SELECT ((date_trunc('month', now() AT TIME ZONE $1) + interval '1 month' + interval '9 hours') AT TIME ZONE $1) AT TIME ZONE 'UTC'"
            })
            .bind(&tz)
            .fetch_one(pool)
            .await?;
            let at = next.assume_utc();
            pl_db::jobs::enqueue(
                pool,
                pl_db::jobs::Enqueue::new(
                    "send_email_reports",
                    SEND_REPORT_WORKER,
                    json!({ "site_id": site_id, "interval": interval }),
                )
                .max_attempts(1)
                .at(at),
            )
            .await?;
        }
    }
    Ok(())
}

fn pct_change(cur: i64, prev: i64) -> i64 {
    match (cur, prev) {
        (0, 0) => 0,
        (_, 0) => 100,
        _ => (((cur - prev) as f64 / prev as f64) * 100.0).round() as i64,
    }
}

fn val(v: &Value, k: &str) -> i64 {
    v[k]["value"]
        .as_f64()
        .map(|f| f.round() as i64)
        .unwrap_or(0)
}

fn rows(v: &Value, key: &str) -> Vec<(String, i64)> {
    v.as_array()
        .map(|a| {
            a.iter()
                .map(|r| {
                    (
                        r[key].as_str().unwrap_or("").to_string(),
                        r["visitors"].as_i64().unwrap_or(0),
                    )
                })
                .collect()
        })
        .unwrap_or_default()
}

/// CE date_range: last full Monday-Sunday week, or last full calendar month (site timezone).
fn report_range(interval: &str, today: Date) -> (Date, Date) {
    if interval == "weekly" {
        let monday = today - Duration::days(today.weekday().number_days_from_monday() as i64);
        (monday - Duration::days(7), monday - Duration::days(1))
    } else {
        let first_this = today.replace_day(1).unwrap();
        let last_prev = first_this - Duration::days(1);
        (last_prev.replace_day(1).unwrap(), last_prev)
    }
}

pub fn register_workers(runner: &mut pl_db::jobs::Runner, st: AppState) {
    runner.register(SEND_REPORT_WORKER, move |job| {
        let st = st.clone();
        async move { send_email_report(&st, &job.args).await }
    });
}

async fn send_email_report(st: &AppState, args: &Value) -> anyhow::Result<()> {
    let site_id = args["site_id"].as_i64().unwrap_or(0);
    let interval = args["interval"].as_str().unwrap_or("weekly");
    let table = if interval == "weekly" {
        "weekly_reports"
    } else {
        "monthly_reports"
    };
    let row: Option<(String, String, Vec<String>)> = sqlx::query_as(&format!(
        "SELECT s.domain, s.timezone, r.recipients::text[] FROM sites s JOIN {table} r ON r.site_id = s.id
         JOIN teams t ON t.id = s.team_id WHERE s.id = $1 AND NOT t.locked"
    ))
    .bind(site_id)
    .fetch_optional(&st.pool)
    .await?;
    let Some((domain, tz, recipients)) = row else {
        return Ok(());
    };
    if recipients.is_empty() {
        return Ok(());
    }
    let today = pl_stats::sql::today_in(&st.pool, &tz).await?;
    let (from, to) = report_range(interval, today);
    let len = (to - from).whole_days() + 1;
    let q = |from: Date, to: Date| {
        pl_stats::Query::new(
            site_id,
            tz.clone(),
            pl_stats::period::DateRange { from, to },
        )
    };
    let metrics = [Metric::Pageviews, Metric::Visitors, Metric::BounceRate];
    let cur = pl_stats::sql::aggregate(&st.pool, &q(from, to), &metrics).await?;
    let prev = pl_stats::sql::aggregate(
        &st.pool,
        &q(from - Duration::days(len), from - Duration::days(1)),
        &metrics,
    )
    .await?;
    let pages = pl_stats::sql::breakdown(
        &st.pool,
        &q(from, to),
        "event:page",
        &[Metric::Visitors],
        5,
        1,
    )
    .await
    .map_err(|e| anyhow::anyhow!(e.0))?;
    let sources = pl_stats::sql::breakdown(
        &st.pool,
        &q(from, to),
        "visit:source",
        &[Metric::Visitors],
        5,
        1,
    )
    .await
    .map_err(|e| anyhow::anyhow!(e.0))?;
    let mut gq = q(from, to);
    gq.goals = pl_stats::sql::load_goals(&st.pool, site_id).await?;
    let goals = if gq.goals.is_empty() {
        Value::Array(vec![])
    } else {
        pl_stats::sql::breakdown(&st.pool, &gq, "event:goal", &[Metric::Visitors], 5, 1)
            .await
            .map_err(|e| anyhow::anyhow!(e.0))?
    };
    let (pages, sources) = (rows(&pages, "page"), rows(&sources, "source"));
    let goals = rows(&goals, "goal");
    let stats = pl_mail::templates::ReportStats {
        visitors: (
            val(&cur, "visitors"),
            Some(pct_change(val(&cur, "visitors"), val(&prev, "visitors"))),
        ),
        pageviews: (
            val(&cur, "pageviews"),
            Some(pct_change(val(&cur, "pageviews"), val(&prev, "pageviews"))),
        ),
        // CE reports bounce rate change in percentage points.
        bounce_rate: (
            val(&cur, "bounce_rate"),
            Some(val(&cur, "bounce_rate") - val(&prev, "bounce_rate")),
        ),
        pages: &pages,
        sources: &sources,
        goals: &goals,
    };
    let report_name = if interval == "weekly" {
        "Weekly".to_string()
    } else {
        from.month().to_string()
    };
    let date_label = format!(
        "{} {} {}",
        to.day(),
        &to.month().to_string()[..3],
        to.year()
    );
    let c = st.web.mail_ctx();
    for email in recipients {
        let member = is_site_member(&st.pool, site_id, &email).await?;
        let dashboard = member.then(|| format!("{}/{}", st.web.base_url, domain));
        let unsub = format!(
            "{}/sites/{}/{interval}-report/unsubscribe?email={}",
            st.web.base_url,
            enc(&domain),
            enc(&email)
        );
        let mail = pl_mail::templates::stats_report(
            &c,
            &email,
            &domain,
            &report_name,
            &date_label,
            &stats,
            dashboard.as_deref(),
            &unsub,
        );
        pl_mail::enqueue(&st.pool, &mail).await?;
    }
    Ok(())
}

fn enc(s: &str) -> String {
    url::form_urlencoded::byte_serialize(s.as_bytes()).collect()
}

async fn is_site_member(pool: &PgPool, site_id: i64, email: &str) -> anyhow::Result<bool> {
    Ok(sqlx::query_scalar(
        "SELECT EXISTS (SELECT 1 FROM users u JOIN team_memberships tm ON tm.user_id = u.id
           JOIN sites s ON s.team_id = tm.team_id
           LEFT JOIN guest_memberships gm ON gm.team_membership_id = tm.id AND gm.site_id = s.id
         WHERE s.id = $1 AND u.email = $2 AND (tm.role <> 'guest' OR gm.id IS NOT NULL))",
    )
    .bind(site_id)
    .bind(email)
    .fetch_one(pool)
    .await?)
}

/// CE TrafficChangeNotifier: at most one notification per 12 hours per rule.
async fn traffic_change_notifier(st: &AppState) -> anyhow::Result<()> {
    let due: Vec<(i64, i64, String, String, i32, Vec<String>)> = sqlx::query_as(
        "SELECT sn.id, s.id, s.domain, COALESCE(sn.type, 'spike'), sn.threshold, sn.recipients::text[]
         FROM spike_notifications sn JOIN sites s ON s.id = sn.site_id JOIN teams t ON t.id = s.team_id
         WHERE (sn.last_sent IS NULL OR sn.last_sent < now() AT TIME ZONE 'UTC' - interval '12 hours')
           AND NOT t.locked AND (t.accept_traffic_until IS NULL OR t.accept_traffic_until > current_date)",
    )
    .fetch_all(&st.pool)
    .await?;
    let c = st.web.mail_ctx();
    for (nid, site_id, domain, kind, threshold, recipients) in due {
        let mut mails = vec![];
        if kind == "spike" {
            let current = pl_stats::sql::current_visitors(&st.pool, site_id).await?;
            if current < threshold as i64 {
                continue;
            }
            let top = |col: &str, skip_blank: bool| {
                format!(
                    "SELECT {col}, count(DISTINCT user_id) FROM events_v2_raw WHERE site_id = $1
                     AND timestamp >= now() AT TIME ZONE 'UTC' - interval '30 minutes' {}
                     GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT 3",
                    if skip_blank {
                        format!("AND {col} <> ''")
                    } else {
                        String::new()
                    }
                )
            };
            let sources: Vec<(String, i64)> = sqlx::query_as(&top("referrer_source", true))
                .bind(site_id)
                .fetch_all(&st.pool)
                .await?;
            let pages: Vec<(String, i64)> = sqlx::query_as(&top("pathname", false))
                .bind(site_id)
                .fetch_all(&st.pool)
                .await?;
            for r in &recipients {
                let link = is_site_member(&st.pool, site_id, r)
                    .await?
                    .then(|| format!("{}/{}", st.web.base_url, domain));
                mails.push(pl_mail::templates::spike_notification(
                    &c,
                    r,
                    &domain,
                    current,
                    &sources,
                    &pages,
                    link.as_deref(),
                ));
            }
        } else {
            let current: i64 = sqlx::query_scalar(
                "SELECT count(DISTINCT user_id) FROM events_v2_raw WHERE site_id = $1
                 AND timestamp >= now() AT TIME ZONE 'UTC' - interval '12 hours'",
            )
            .bind(site_id)
            .fetch_one(&st.pool)
            .await?;
            if current >= threshold as i64 {
                continue;
            }
            for r in &recipients {
                let member = is_site_member(&st.pool, site_id, r).await?;
                let dash = member.then(|| format!("{}/{}", st.web.base_url, domain));
                let inst = member.then(|| format!("{}/{}/installation", st.web.base_url, domain));
                mails.push(pl_mail::templates::drop_notification(
                    &c,
                    r,
                    &domain,
                    current,
                    dash.as_deref(),
                    inst.as_deref(),
                ));
            }
        }
        for m in mails {
            pl_mail::enqueue(&st.pool, &m).await?;
        }
        sqlx::query(
            "UPDATE spike_notifications SET last_sent = now() AT TIME ZONE 'UTC' WHERE id = $1",
        )
        .bind(nid)
        .execute(&st.pool)
        .await?;
    }
    Ok(())
}

/// CE CleanUserSessions + CleanInvitations (48 h), plus finished jobs older than a week
/// (Oban's pruner).
async fn cleanup(pool: &PgPool) -> anyhow::Result<()> {
    sqlx::query("DELETE FROM user_sessions WHERE timeout_at < now() AT TIME ZONE 'UTC'")
        .execute(pool)
        .await?;
    for t in [
        "guest_invitations",
        "team_invitations",
        "team_site_transfers",
    ] {
        sqlx::query(&format!(
            "DELETE FROM {t} WHERE inserted_at < now() AT TIME ZONE 'UTC' - interval '48 hours'"
        ))
        .execute(pool)
        .await?;
    }
    sqlx::query(
        "DELETE FROM oban_jobs WHERE state IN ('completed', 'discarded', 'cancelled')
         AND COALESCE(completed_at, discarded_at, cancelled_at) < now() AT TIME ZONE 'UTC' - interval '7 days'",
    )
    .execute(pool)
    .await?;
    Ok(())
}

#[derive(Deserialize)]
pub struct UnsubQ {
    email: String,
}

/// CE GET /sites/:domain/weekly-report/unsubscribe?email= (and monthly).
pub async fn unsubscribe(
    State(st): State<AppState>,
    Path((domain, kind)): Path<(String, String)>,
    Query(q): Query<UnsubQ>,
) -> Response {
    let table = match kind.as_str() {
        "weekly-report" => "weekly_reports",
        "monthly-report" => "monthly_reports",
        _ => return (axum::http::StatusCode::NOT_FOUND, "Not found").into_response(),
    };
    let _ = sqlx::query(&format!(
        "UPDATE {table} r SET recipients = array_remove(recipients, $2::citext), updated_at = now() AT TIME ZONE 'UTC'
         FROM sites s WHERE s.id = r.site_id AND s.domain = $1"
    ))
    .bind(&domain)
    .bind(&q.email)
    .execute(&st.pool)
    .await;
    let esc = |s: &str| {
        s.replace('&', "&amp;")
            .replace('<', "&lt;")
            .replace('>', "&gt;")
    };
    Html(format!(
        "<!doctype html><meta charset=utf-8><meta name=viewport content=\"width=device-width\"><title>Unsubscribed</title>\
         <body style=\"font-family:system-ui;max-width:32rem;margin:4rem auto;padding:0 1rem\">\
         <h1>Unsubscribed</h1><p>{} will no longer receive {} reports for {}.</p></body>",
        esc(&q.email),
        if table == "weekly_reports" { "weekly" } else { "monthly" },
        esc(&domain)
    ))
    .into_response()
}

#[cfg(test)]
mod tests {
    use super::*;
    use time::macros::date;

    #[test]
    fn ranges_like_ce() {
        // Wednesday 2026-12-09 -> Mon 2026-11-30 .. Sun 2026-12-06
        assert_eq!(
            report_range("weekly", date!(2026 - 12 - 09)),
            (date!(2026 - 11 - 30), date!(2026 - 12 - 06))
        );
        assert_eq!(
            report_range("weekly", date!(2026 - 12 - 07)),
            (date!(2026 - 11 - 30), date!(2026 - 12 - 06))
        );
        assert_eq!(
            report_range("monthly", date!(2026 - 03 - 01)),
            (date!(2026 - 02 - 01), date!(2026 - 02 - 28))
        );
        assert_eq!(pct_change(150, 100), 50);
        assert_eq!(pct_change(5, 0), 100);
    }
}
