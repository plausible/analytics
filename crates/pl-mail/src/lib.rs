//! Outgoing email with Plausible CE's settings: `MAILER_ADAPTER` (Bamboo.Mua = SMTP, plus
#![allow(clippy::too_many_arguments)]
//! Postmark, Mailgun, Mandrill, SendGrid, Local), `MAILER_EMAIL`, `MAILER_NAME`,
//! `SMTP_HOST_ADDR`, `SMTP_HOST_PORT`, `SMTP_HOST_SSL_ENABLED`, `SMTP_USER_NAME`,
//! `SMTP_USER_PWD`, `POSTMARK_API_KEY`, `MAILGUN_API_KEY`, `MAILGUN_DOMAIN`,
//! `MAILGUN_BASE_URI`, `MANDRILL_API_KEY`, `SENDGRID_API_KEY`.
//!
//! Mail goes through the job queue (`enqueue`), so a flaky relay is retried with backoff.
//! Subjects and wording follow CE's `PlausibleWeb.Email` templates (see `templates`).

pub mod templates;

use std::sync::Arc;

use lettre::message::{header::ContentType, Mailbox, MultiPart, SinglePart};
use lettre::transport::smtp::authentication::Credentials;
use lettre::{AsyncSmtpTransport, AsyncTransport, Tokio1Executor};
use serde::{Deserialize, Serialize};

/// Job worker name for queued mail.
pub const WORKER: &str = "Plausible.Mailer.Deliver";
pub const QUEUE: &str = "mailer";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Email {
    pub to: String,
    pub subject: String,
    pub html: String,
    pub text: String,
    /// CE's Postmark tag (e.g. "activation-email").
    #[serde(default)]
    pub tag: String,
}

#[derive(Clone)]
enum Transport {
    Smtp(AsyncSmtpTransport<Tokio1Executor>),
    Postmark {
        key: String,
    },
    Mailgun {
        key: String,
        domain: String,
        base: String,
    },
    Mandrill {
        key: String,
    },
    SendGrid {
        key: String,
    },
    /// Bamboo.LocalAdapter / nothing configured: log only.
    Log,
}

#[derive(Clone)]
pub struct Mailer {
    transport: Transport,
    from: Mailbox,
    http: reqwest::Client,
}

fn var(k: &str) -> Option<String> {
    std::env::var(k)
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
}

fn bool_var(k: &str) -> Option<bool> {
    var(k).map(|v| matches!(v.as_str(), "true" | "1"))
}

impl Mailer {
    /// Reads CE's mailer variables. `base_host` is the host of BASE_URL, CE's default sender
    /// domain (`plausible@<host>`).
    pub fn from_env(base_host: &str) -> anyhow::Result<Self> {
        let email = var("MAILER_EMAIL").unwrap_or_else(|| format!("plausible@{base_host}"));
        let from: Mailbox = match var("MAILER_NAME") {
            Some(name) => format!("{name} <{email}>").parse()?,
            None => email.parse()?,
        };
        let adapter = var("MAILER_ADAPTER").unwrap_or_else(|| "Bamboo.Mua".into());
        let need = |k: &str| var(k).ok_or_else(|| anyhow::anyhow!("{adapter} needs {k}"));
        let transport = match adapter.as_str() {
            "Bamboo.Mua" | "Bamboo.SMTPAdapter" => match var("SMTP_HOST_ADDR") {
                None => {
                    tracing::warn!("SMTP_HOST_ADDR is not set; emails will only be logged");
                    Transport::Log
                }
                Some(host) => {
                    let port: u16 = var("SMTP_HOST_PORT")
                        .map(|p| p.parse())
                        .transpose()?
                        .unwrap_or(587);
                    let ssl = bool_var("SMTP_HOST_SSL_ENABLED").unwrap_or(port == 465);
                    let mut b = if ssl {
                        AsyncSmtpTransport::<Tokio1Executor>::relay(&host)?
                    } else {
                        // Like Mua: plain TCP, upgrading with STARTTLS when the server offers it.
                        AsyncSmtpTransport::<Tokio1Executor>::starttls_relay(&host).or_else(
                            |_| {
                                Ok::<_, lettre::transport::smtp::Error>(AsyncSmtpTransport::<
                                    Tokio1Executor,
                                >::builder_dangerous(
                                    &host
                                ))
                            },
                        )?
                    };
                    b = b
                        .port(port)
                        .timeout(Some(std::time::Duration::from_secs(20)));
                    match (var("SMTP_USER_NAME"), var("SMTP_USER_PWD")) {
                        (Some(u), Some(p)) => b = b.credentials(Credentials::new(u, p)),
                        (None, None) => {}
                        _ => anyhow::bail!(
                            "Both SMTP_USER_NAME and SMTP_USER_PWD must be set for SMTP authentication."
                        ),
                    }
                    Transport::Smtp(b.build())
                }
            },
            "Bamboo.PostmarkAdapter" => Transport::Postmark {
                key: need("POSTMARK_API_KEY")?,
            },
            "Bamboo.MailgunAdapter" => Transport::Mailgun {
                key: need("MAILGUN_API_KEY")?,
                domain: need("MAILGUN_DOMAIN")?,
                base: var("MAILGUN_BASE_URI")
                    .unwrap_or_else(|| "https://api.mailgun.net/v3".into()),
            },
            "Bamboo.MandrillAdapter" => Transport::Mandrill {
                key: need("MANDRILL_API_KEY")?,
            },
            "Bamboo.SendGridAdapter" => Transport::SendGrid {
                key: need("SENDGRID_API_KEY")?,
            },
            "Bamboo.LocalAdapter" | "Bamboo.TestAdapter" => Transport::Log,
            other => anyhow::bail!("Unknown mailer_adapter: {other:?}"),
        };
        Ok(Self {
            transport,
            from,
            http: reqwest::Client::builder()
                .timeout(std::time::Duration::from_secs(10))
                .build()?,
        })
    }

    pub fn log_only() -> Self {
        Self {
            transport: Transport::Log,
            from: "plausible@localhost".parse().unwrap(),
            http: reqwest::Client::new(),
        }
    }

    pub fn is_configured(&self) -> bool {
        !matches!(self.transport, Transport::Log)
    }

    pub async fn send(&self, e: &Email) -> anyhow::Result<()> {
        let from_email = self.from.email.to_string();
        let from_full = self.from.to_string();
        match &self.transport {
            Transport::Log => {
                tracing::info!(to = %e.to, subject = %e.subject, "email (not sent: no mailer configured)\n{}", e.text);
                Ok(())
            }
            Transport::Smtp(t) => {
                let msg = lettre::Message::builder()
                    .from(self.from.clone())
                    .to(e.to.parse()?)
                    .subject(&e.subject)
                    .multipart(
                        MultiPart::alternative()
                            .singlepart(SinglePart::builder().header(ContentType::TEXT_PLAIN).body(e.text.clone()))
                            .singlepart(SinglePart::builder().header(ContentType::TEXT_HTML).body(e.html.clone())),
                    )?;
                t.send(msg).await?;
                Ok(())
            }
            Transport::Postmark { key } => {
                self.post(
                    self.http
                        .post("https://api.postmarkapp.com/email")
                        .header("X-Postmark-Server-Token", key)
                        .json(&serde_json::json!({
                            "From": from_full, "To": e.to, "Subject": e.subject,
                            "HtmlBody": e.html, "TextBody": e.text, "Tag": e.tag,
                        })),
                )
                .await
            }
            Transport::Mailgun { key, domain, base } => {
                self.post(
                    self.http
                        .post(format!("{}/{domain}/messages", base.trim_end_matches('/')))
                        .basic_auth("api", Some(key))
                        .form(&[
                            ("from", from_full.as_str()),
                            ("to", e.to.as_str()),
                            ("subject", e.subject.as_str()),
                            ("html", e.html.as_str()),
                            ("text", e.text.as_str()),
                            ("o:tag", e.tag.as_str()),
                        ]),
                )
                .await
            }
            Transport::Mandrill { key } => {
                self.post(self.http.post("https://mandrillapp.com/api/1.0/messages/send.json").json(
                    &serde_json::json!({"key": key, "message": {
                        "from_email": from_email, "from_name": self.from.name,
                        "to": [{"email": e.to}], "subject": e.subject,
                        "html": e.html, "text": e.text, "tags": [e.tag]}}),
                ))
                .await
            }
            Transport::SendGrid { key } => {
                self.post(self.http.post("https://api.sendgrid.com/v3/mail/send").bearer_auth(key).json(
                    &serde_json::json!({
                        "personalizations": [{"to": [{"email": e.to}]}],
                        "from": {"email": from_email, "name": self.from.name},
                        "subject": e.subject,
                        "content": [{"type": "text/plain", "value": e.text}, {"type": "text/html", "value": e.html}],
                    }),
                ))
                .await
            }
        }
    }

    async fn post(&self, req: reqwest::RequestBuilder) -> anyhow::Result<()> {
        let res = req.send().await?;
        if !res.status().is_success() {
            let status = res.status();
            let body = res.text().await.unwrap_or_default();
            anyhow::bail!(
                "mail API returned {status}: {}",
                body.chars().take(300).collect::<String>()
            );
        }
        Ok(())
    }
}

/// Queues an email for delivery. `SMTP_RETRIES` (default 2, as in CE docs) sets retries.
pub async fn enqueue(pool: &pl_db::sqlx::PgPool, email: &Email) -> anyhow::Result<i64> {
    let retries: i32 = var("SMTP_RETRIES")
        .and_then(|v| v.parse().ok())
        .unwrap_or(2);
    pl_db::jobs::enqueue(
        pool,
        pl_db::jobs::Enqueue::new(QUEUE, WORKER, serde_json::to_value(email)?)
            .max_attempts(retries + 1),
    )
    .await
}

/// Registers the delivery worker on the shared job runner.
pub fn register_worker(runner: &mut pl_db::jobs::Runner, mailer: Arc<Mailer>) {
    runner.register(WORKER, move |job| {
        let mailer = mailer.clone();
        async move {
            let email: Email = serde_json::from_value(job.args)?;
            mailer.send(&email).await
        }
    });
}
