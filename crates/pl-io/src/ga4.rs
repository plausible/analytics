//! Google Analytics 4 import: ports of `Plausible.Google.API` (OAuth), `GA4.HTTP`,
//! `GA4.API`, `GA4.ReportRequest` and `Imported.GoogleAnalytics4` (row mapping).
//!
//! Flow, as in CE: `authorize_url` → Google → `/auth/google/callback?code&state` →
//! `exchange_code` → the user picks a property from `list_properties` → `start_import`
//! (date range from the property's first/last day with data, clamped like CSV imports).
//! The job fetches the 9 reports, 200 000 rows per page, and writes each page with `COPY`.
//! On HTTP 429/5xx/socket errors CE keeps the rows so far and resumes the same import from
//! that report and offset 65 minutes later; this port does the same.

use std::io::Write;

use pl_db::jobs::{Enqueue, Job};
use serde_json::{json, Value};
use sqlx::PgPool;
use time::Date;

use crate::csv::Cell;
use crate::import::{self, PermanentError, Source};
use crate::tables::{self, Table};
use crate::workers::{ImportOutcome, IoConfig};

pub const PER_PAGE: u64 = 200_000;
const REPORTING_API: &str = "https://analyticsdata.googleapis.com";
const ADMIN_API: &str = "https://analyticsadmin.googleapis.com";
const TOKEN_URL: &str = "https://www.googleapis.com/oauth2/v4/token";
const IMPORT_SCOPE: &str = "email https://www.googleapis.com/auth/analytics.readonly";
const SEARCH_CONSOLE_SCOPE: &str = "email https://www.googleapis.com/auth/webmasters.readonly";
const MISSING: [&str; 4] = ["(none)", "(not set)", "(not provided)", "(other)"];

#[derive(Clone, Debug)]
pub struct OAuthClient {
    pub client_id: String,
    pub client_secret: String,
    /// `<BASE_URL>/auth/google/callback`
    pub redirect_uri: String,
}

impl OAuthClient {
    /// `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` and `BASE_URL`, as CE.
    pub fn from_env() -> Option<Self> {
        let id = std::env::var("GOOGLE_CLIENT_ID")
            .ok()
            .filter(|s| !s.is_empty())?;
        let secret = std::env::var("GOOGLE_CLIENT_SECRET")
            .ok()
            .filter(|s| !s.is_empty())?;
        let base = std::env::var("BASE_URL").unwrap_or_else(|_| "http://localhost:8000".into());
        Some(Self {
            client_id: id,
            client_secret: secret,
            redirect_uri: format!("{}/auth/google/callback", base.trim_end_matches('/')),
        })
    }

    /// `import_authorize_url/1`. `state` must be a signed, expiring token naming the site
    /// and the "import" context (CE: Phoenix.Token, max age 1 h); the server signs it.
    pub fn authorize_url(&self, state: &str) -> String {
        self.authorize_url_for(state, IMPORT_SCOPE)
    }

    /// `search_console_authorize_url/1`: the same flow with the Search Console scope.
    pub fn search_console_authorize_url(&self, state: &str) -> String {
        self.authorize_url_for(state, SEARCH_CONSOLE_SCOPE)
    }

    fn authorize_url_for(&self, state: &str, scope: &str) -> String {
        format!(
            "https://accounts.google.com/o/oauth2/v2/auth?client_id={}&redirect_uri={}&prompt=consent&response_type=code&access_type=offline&scope={}&state={}",
            self.client_id,
            self.redirect_uri,
            form_encode(scope),
            state
        )
    }

    /// `fetch_access_token!/1`: returns (access_token, refresh_token, expires_at UTC).
    pub async fn exchange_code(&self, code: &str) -> anyhow::Result<Tokens> {
        let body: Value = http()
            .post(TOKEN_URL)
            .form(&[
                ("client_id", self.client_id.as_str()),
                ("client_secret", self.client_secret.as_str()),
                ("code", code),
                ("grant_type", "authorization_code"),
                ("redirect_uri", self.redirect_uri.as_str()),
            ])
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        Tokens::from_response(&body, None)
    }

    pub async fn refresh(&self, refresh_token: &str) -> anyhow::Result<Tokens> {
        let body: Value = http()
            .post(TOKEN_URL)
            .form(&[
                ("client_id", self.client_id.as_str()),
                ("client_secret", self.client_secret.as_str()),
                ("refresh_token", refresh_token),
                ("grant_type", "refresh_token"),
                ("redirect_uri", self.redirect_uri.as_str()),
            ])
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        Tokens::from_response(&body, Some(refresh_token))
    }

    /// `maybe_refresh_token/1`: refreshes when the token expires within 30 s.
    pub async fn fresh_access_token(&self, t: &Tokens) -> anyhow::Result<String> {
        let soon = time::OffsetDateTime::now_utc() + time::Duration::seconds(30);
        if t.expires_at.assume_utc() < soon {
            Ok(self.refresh(&t.refresh_token).await?.access_token)
        } else {
            Ok(t.access_token.clone())
        }
    }
}

fn form_encode(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'*' | b'-' | b'.' | b'_' => {
                out.push(b as char)
            }
            b' ' => out.push('+'),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

fn http() -> reqwest::Client {
    reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(80))
        .build()
        .expect("http client")
}

#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct Tokens {
    pub access_token: String,
    pub refresh_token: String,
    /// naive UTC, like CE's `NaiveDateTime`
    pub expires_at: time::PrimitiveDateTime,
    /// The `email` claim of the `id_token` (Search Console stores it on `google_auth`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub email: Option<String>,
}

impl Tokens {
    fn from_response(body: &Value, keep_refresh: Option<&str>) -> anyhow::Result<Self> {
        let access = body["access_token"]
            .as_str()
            .ok_or_else(|| anyhow::anyhow!("no access_token in Google response"))?;
        let refresh = body["refresh_token"]
            .as_str()
            .or(keep_refresh)
            .ok_or_else(|| anyhow::anyhow!("no refresh_token in Google response"))?;
        let expires_in = body["expires_in"].as_i64().unwrap_or(3600);
        let now = time::OffsetDateTime::now_utc() + time::Duration::seconds(expires_in);
        let email = body["id_token"]
            .as_str()
            .and_then(|t| t.split('.').nth(1))
            .and_then(|b| {
                use base64::Engine;
                base64::engine::general_purpose::URL_SAFE_NO_PAD
                    .decode(b.trim_end_matches('='))
                    .ok()
            })
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .and_then(|v| v["email"].as_str().map(String::from));
        Ok(Self {
            access_token: access.into(),
            refresh_token: refresh.into(),
            expires_at: time::PrimitiveDateTime::new(now.date(), now.time()),
            email,
        })
    }

    fn expires_iso(&self) -> String {
        format!("{}T{}", self.expires_at.date(), self.expires_at.time())
    }
}

/// `GA4.API.list_properties/1`: [(account label, [(property label, property id)])].
pub async fn list_properties(
    access_token: &str,
) -> anyhow::Result<Vec<(String, Vec<(String, String)>)>> {
    let body: Value = http()
        .get(format!("{ADMIN_API}/v1beta/accountSummaries?pageSize=200"))
        .bearer_auth(access_token)
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    let mut out = Vec::new();
    for acc in body["accountSummaries"].as_array().into_iter().flatten() {
        let Some(props) = acc["propertySummaries"].as_array() else {
            continue;
        };
        let label = format!(
            "{} ({})",
            acc["displayName"].as_str().unwrap_or(""),
            acc["account"].as_str().unwrap_or("")
        );
        let props = props
            .iter()
            .map(|p| {
                let id = p["property"].as_str().unwrap_or("").to_string();
                (
                    format!("{} ({id})", p["displayName"].as_str().unwrap_or("")),
                    id,
                )
            })
            .collect();
        out.push((label, props));
    }
    Ok(out)
}

/// First (`desc = false`) or last day with data, from 2015-08-14 to today.
pub async fn boundary_date(
    access_token: &str,
    property: &str,
    last: bool,
) -> anyhow::Result<Option<Date>> {
    let today = time::OffsetDateTime::now_utc().date();
    let body = json!({"requests": [{
        "property": property,
        "dateRanges": [{"startDate": "2015-08-14", "endDate": today.to_string()}],
        "dimensions": [{"name": "date"}],
        "metrics": [{"name": "screenPageViews"}],
        "orderBys": [{"dimension": {"dimensionName": "date", "orderType": "ALPHANUMERIC"}, "desc": last}],
        "limit": 1
    }]});
    let resp: Value = http()
        .post(format!("{REPORTING_API}/v1beta/{property}:batchRunReports"))
        .bearer_auth(access_token)
        .json(&body)
        .send()
        .await?
        .error_for_status()?
        .json()
        .await?;
    Ok(resp["reports"][0]["rows"][0]["dimensionValues"][0]["value"]
        .as_str()
        .and_then(crate::csv::parse_date))
}

/// Starts a GA4 import after the user picked a property (`GoogleAnalyticsController.confirm`).
pub async fn start_import(
    pool: &PgPool,
    site_id: i64,
    user_id: Option<i64>,
    property: &str,
    start: Date,
    end: Date,
    tokens: &Tokens,
) -> Result<i64, import::NewImportError> {
    let args = json!({
        "property": property,
        "start_date": start.to_string(),
        "end_date": end.to_string(),
        "access_token": tokens.access_token,
        "refresh_token": tokens.refresh_token,
        "token_expires_at": tokens.expires_iso(),
    });
    import::new_import(
        pool,
        site_id,
        user_id,
        Source::GoogleAnalytics4,
        Some(property),
        start,
        end,
        args,
    )
    .await
}

pub struct ReportRequest {
    pub dataset: &'static str,
    pub dimensions: &'static [&'static str],
    pub metrics: &'static [&'static str],
    pub filter: Option<Value>,
}

const BOUNCES: &str = "bounces = sessions - engagedSessions";

/// `ReportRequest.full_report/0`, in CE's order (resume points refer to it).
pub fn full_report() -> Vec<ReportRequest> {
    let std5: &'static [&'static str] = &[
        "screenPageViews",
        "totalUsers",
        "sessions",
        BOUNCES,
        "userEngagementDuration",
    ];
    vec![
        ReportRequest {
            dataset: "imported_visitors",
            dimensions: &["date"],
            metrics: &[
                "totalUsers",
                "screenPageViews",
                BOUNCES,
                "sessions",
                "userEngagementDuration",
            ],
            filter: None,
        },
        ReportRequest {
            dataset: "imported_sources",
            dimensions: &[
                "date",
                "sessionSource",
                "sessionDefaultChannelGroup",
                "sessionMedium",
                "sessionCampaignName",
                "sessionManualAdContent",
                "sessionGoogleAdsKeyword",
            ],
            metrics: &[
                "screenPageViews",
                "totalUsers",
                "sessions",
                BOUNCES,
                "userEngagementDuration",
            ],
            filter: None,
        },
        ReportRequest {
            dataset: "imported_pages",
            dimensions: &["date", "hostName", "pagePath"],
            metrics: &[
                "totalUsers",
                "activeUsers",
                "screenPageViews",
                "sessions",
                "userEngagementDuration",
            ],
            filter: None,
        },
        ReportRequest {
            dataset: "imported_entry_pages",
            dimensions: &["date", "landingPage"],
            metrics: &[
                "screenPageViews",
                "totalUsers",
                "sessions",
                "userEngagementDuration",
                BOUNCES,
            ],
            filter: None,
        },
        ReportRequest {
            dataset: "imported_custom_events",
            dimensions: &["date", "eventName", "linkUrl"],
            metrics: &["totalUsers", "eventCount"],
            filter: Some(json!({"notExpression": {"filter": {
                "fieldName": "eventName",
                "inListFilter": {"values": ["page_view", "session_start", "first_visit", "user_engagement"], "caseSensitive": true}
            }}})),
        },
        ReportRequest {
            dataset: "imported_locations",
            dimensions: &["date", "countryId", "region", "city"],
            metrics: std5,
            filter: None,
        },
        ReportRequest {
            dataset: "imported_devices",
            dimensions: &["date", "deviceCategory"],
            metrics: std5,
            filter: None,
        },
        ReportRequest {
            dataset: "imported_browsers",
            dimensions: &["date", "browser"],
            metrics: std5,
            filter: None,
        },
        ReportRequest {
            dataset: "imported_operating_systems",
            dimensions: &["date", "operatingSystem", "operatingSystemVersion"],
            metrics: std5,
            filter: None,
        },
    ]
}

/// The `batchRunReports` body CE sends for one page.
pub fn request_body(
    r: &ReportRequest,
    property: &str,
    start: Date,
    end: Date,
    offset: u64,
) -> Value {
    let metrics: Vec<Value> = r
        .metrics
        .iter()
        .map(|m| match m.split_once(" = ") {
            Some((name, expr)) => json!({"name": name, "expression": expr}),
            None => json!({"name": m}),
        })
        .collect();
    json!({"requests": [{
        "property": property,
        "dateRanges": [{"startDate": start.to_string(), "endDate": end.to_string()}],
        "dimensions": r.dimensions.iter().map(|d| json!({"name": d})).collect::<Vec<_>>(),
        "metrics": metrics,
        "orderBys": [{"dimension": {"dimensionName": "date", "orderType": "ALPHANUMERIC"}, "desc": true}],
        "dimensionFilter": r.filter.clone().unwrap_or(Value::Null),
        "limit": PER_PAGE,
        "offset": offset,
    }]})
}

/// One report row as name → value maps.
pub struct Row {
    pub dims: std::collections::HashMap<String, String>,
    pub mets: std::collections::HashMap<String, String>,
}

/// `convert_to_maps/1`: (rows, rowCount).
pub fn parse_report(body: &Value) -> anyhow::Result<(Vec<Row>, u64)> {
    let report = body["reports"]
        .get(0)
        .ok_or_else(|| PermanentError(format!("GA4: no report in response: {body}")))?;
    let count = report["rowCount"].as_u64().unwrap_or(0);
    let names = |k: &str| -> Vec<String> {
        report[k]
            .as_array()
            .into_iter()
            .flatten()
            .map(|h| h["name"].as_str().unwrap_or("").to_string())
            .collect()
    };
    let (dh, mh) = (names("dimensionHeaders"), names("metricHeaders"));
    let vals = |v: &Value| -> Vec<String> {
        v.as_array()
            .into_iter()
            .flatten()
            .map(|x| x["value"].as_str().unwrap_or("").to_string())
            .collect()
    };
    let rows = report["rows"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|r| Row {
            dims: dh
                .iter()
                .cloned()
                .zip(vals(&r["dimensionValues"]))
                .collect(),
            mets: mh.iter().cloned().zip(vals(&r["metricValues"])).collect(),
        })
        .collect();
    Ok((rows, count))
}

fn num(r: &Row, k: &str) -> anyhow::Result<u64> {
    let v = r
        .mets
        .get(k)
        .ok_or_else(|| anyhow::anyhow!("GA4 row lacks metric {k}"))?;
    let f: f64 = v
        .parse()
        .map_err(|_| anyhow::anyhow!("GA4 metric {k}: {v:?}"))?;
    Ok(f.round().max(0.0) as u64) // Elixir round/1: half away from zero
}

fn dim<'a>(r: &'a Row, k: &str) -> anyhow::Result<&'a str> {
    r.dims
        .get(k)
        .map(String::as_str)
        .ok_or_else(|| anyhow::anyhow!("GA4 row lacks dimension {k}"))
}

fn missing_or<'a>(v: &'a str, default: &'a str) -> &'a str {
    if MISSING.contains(&v) {
        default
    } else {
        v
    }
}

fn capitalize(s: &str) -> String {
    let mut c = s.chars();
    match c.next() {
        Some(f) => f
            .to_uppercase()
            .chain(c.flat_map(char::to_lowercase))
            .collect(),
        None => String::new(),
    }
}

fn parse_source(s: &str) -> String {
    match s {
        "(direct)" => String::new(),
        "google" => "Google".into(),
        "bing" => "Bing".into(),
        "duckduckgo" => "DuckDuckGo".into(),
        r => pl_ingest::source::from_referrer(&format!("https://{r}")).unwrap_or_default(),
    }
}

fn browser(b: &str) -> &str {
    match b {
        "User-Agent:Opera" => "Opera",
        "Mozilla Compatible Agent" | "Android Webview" | "Android Browser" | "Safari (in-app)" => {
            "Mobile App"
        }
        "User-Agent: Mozilla" => "Firefox",
        "(not set)" => "",
        o => o,
    }
}

fn os(o: &str) -> &str {
    match o {
        "Macintosh" => "Mac",
        "Linux" => "GNU/Linux",
        "(not set)" => "",
        o => o,
    }
}

/// Plausible's name for GA4 event names.
fn event_name(n: &str) -> &str {
    match n {
        "file_download" => "File Download",
        "click" => "Outbound Link: Click",
        n => n,
    }
}

/// `URI.parse(path).path`: drops query and fragment.
fn uri_path(p: &str) -> &str {
    p.split(['?', '#']).next().unwrap_or(p)
}

/// City geoname id from GA4's city name and country (`Location.get_city/2`).
/// CE uses the GeoNames cities500 list; without it the city is left unknown (0).
pub type CityLookup = dyn Fn(&str, &str) -> Option<u64> + Send + Sync;

/// `new_from_report/4`: the row for `table` in `tables::*.columns` order plus the stored
/// extras (`channel` for sources, `exits` for pages), or `None` for rows without a date.
pub fn map_row(
    table: &str,
    r: &Row,
    city: &CityLookup,
) -> anyhow::Result<Option<(Vec<Cell>, Vec<Cell>)>> {
    let date_s = dim(r, "date")?;
    if MISSING.contains(&date_s) {
        return Ok(None);
    }
    let date =
        crate::csv::parse_date(date_s).ok_or_else(|| anyhow::anyhow!("GA4 date {date_s:?}"))?;
    let d = Cell::Date(date);
    let s = |v: &str| Cell::Str(v.to_string());
    let n = |k: &str| num(r, k).map(Cell::Int);
    let vvdbp = |cells: &mut Vec<Cell>| -> anyhow::Result<()> {
        cells.extend([
            n("totalUsers")?,
            n("sessions")?,
            n("userEngagementDuration")?,
            n("bounces")?,
            n("screenPageViews")?,
        ]);
        Ok(())
    };
    let none = Vec::new();
    Ok(Some(match table {
        "imported_visitors" => (
            vec![
                d,
                n("totalUsers")?,
                n("screenPageViews")?,
                n("bounces")?,
                n("sessions")?,
                n("userEngagementDuration")?,
            ],
            none,
        ),
        "imported_sources" => (
            vec![
                d,
                s(&parse_source(dim(r, "sessionSource")?)),
                s(""),
                s(""),
                s(missing_or(dim(r, "sessionMedium")?, "")),
                s(missing_or(dim(r, "sessionCampaignName")?, "")),
                s(missing_or(dim(r, "sessionManualAdContent")?, "")),
                s(missing_or(dim(r, "sessionGoogleAdsKeyword")?, "")),
                n("screenPageViews")?,
                n("totalUsers")?,
                n("sessions")?,
                n("userEngagementDuration")?,
                n("bounces")?,
            ],
            vec![s(dim(r, "sessionDefaultChannelGroup")?)],
        ),
        "imported_pages" => (
            vec![
                d,
                s(dim(r, "hostName")?
                    .strip_prefix("www.")
                    .unwrap_or(dim(r, "hostName")?)),
                s(uri_path(dim(r, "pagePath")?)),
                n("sessions")?,
                n("totalUsers")?,
                n("screenPageViews")?,
                Cell::Int(0),
                Cell::Int(0),
                n("userEngagementDuration")?,
                n("sessions")?,
            ],
            vec![Cell::Int(0)],
        ),
        "imported_entry_pages" => (
            vec![
                d,
                s(dim(r, "landingPage")?),
                n("totalUsers")?,
                n("sessions")?,
                n("userEngagementDuration")?,
                n("bounces")?,
                n("screenPageViews")?,
            ],
            none,
        ),
        "imported_custom_events" => (
            vec![
                d,
                s(event_name(dim(r, "eventName")?)),
                s(dim(r, "linkUrl")?),
                s(""),
                n("totalUsers")?,
                n("eventCount")?,
            ],
            none,
        ),
        "imported_locations" => {
            let country = missing_or(dim(r, "countryId")?, "");
            let city_name = missing_or(dim(r, "city")?, "");
            let mut c = vec![
                d,
                s(country),
                s(missing_or(dim(r, "region")?, "")),
                Cell::Int(city(city_name, country).unwrap_or(0)),
            ];
            vvdbp(&mut c)?;
            (c, none)
        }
        "imported_devices" => {
            let mut c = vec![d, s(&capitalize(dim(r, "deviceCategory")?))];
            vvdbp(&mut c)?;
            (c, none)
        }
        "imported_browsers" => {
            let mut c = vec![d, s(browser(dim(r, "browser")?)), s("")];
            vvdbp(&mut c)?;
            (c, none)
        }
        "imported_operating_systems" => {
            let mut c = vec![
                d,
                s(os(dim(r, "operatingSystem")?)),
                s(dim(r, "operatingSystemVersion")?),
            ];
            vvdbp(&mut c)?;
            (c, none)
        }
        other => anyhow::bail!("unknown GA4 dataset {other}"),
    }))
}

#[derive(Debug)]
enum FetchError {
    /// 429: resume later from this offset without retrying (CE)
    RateLimited(u64),
    /// 5xx / socket: retried up to 5 times, then resumed later (CE's recoverable errors)
    Recoverable(u64),
    Other(anyhow::Error),
}

async fn fetch_page(
    client: &reqwest::Client,
    token: &str,
    property: &str,
    body: &Value,
    offset: u64,
) -> Result<(Vec<Row>, u64), FetchError> {
    let resp = client
        .post(format!("{REPORTING_API}/v1beta/{property}:batchRunReports"))
        .bearer_auth(token)
        .json(body)
        .send()
        .await
        .map_err(|_| FetchError::Recoverable(offset))?;
    let status = resp.status();
    if status.as_u16() == 429 {
        return Err(FetchError::RateLimited(offset));
    }
    if status.is_server_error() {
        return Err(FetchError::Recoverable(offset));
    }
    let v: Value = resp
        .json()
        .await
        .map_err(|_| FetchError::Recoverable(offset))?;
    if !status.is_success() {
        return Err(FetchError::Other(
            PermanentError(format!("GA4 request failed with {status}: {v}")).into(),
        ));
    }
    parse_report(&v).map_err(FetchError::Other)
}

async fn copy_rows(
    pool: &PgPool,
    table: &Table,
    site_id: i64,
    import_id: i64,
    rows: &[(Vec<Cell>, Vec<Cell>)],
) -> anyhow::Result<()> {
    if rows.is_empty() {
        return Ok(());
    }
    let mut cols: Vec<&str> = vec!["site_id", "import_id"];
    cols.extend(table.columns.iter().map(|c| c.0));
    cols.extend(tables::extra_stored_columns(table));
    let mut buf = Vec::with_capacity(rows.len() * 96);
    for (cells, extra) in rows {
        let mut all = cells.clone();
        all.extend(extra.iter().cloned());
        import::encode_copy_row(&mut buf, site_id, import_id, &all);
    }
    let mut conn = pool.acquire().await?;
    let mut copy = conn
        .copy_in_raw(&format!(
            "COPY {} ({}) FROM STDIN",
            table.name,
            cols.join(", ")
        ))
        .await?;
    copy.send(buf).await?;
    copy.finish().await?;
    Ok(())
}

/// Job body for `source = google_analytics_4`.
pub async fn run_import(
    pool: &PgPool,
    cfg: &IoConfig,
    job: &Job,
    site_id: i64,
    import_id: i64,
    start: Date,
    end: Date,
) -> anyhow::Result<ImportOutcome> {
    let oauth = cfg.google.clone().ok_or_else(|| {
        PermanentError("GA4 import needs GOOGLE_CLIENT_ID and GOOGLE_CLIENT_SECRET".into())
    })?;
    let a = &job.args;
    let property = a["property"]
        .as_str()
        .ok_or_else(|| PermanentError("no property".into()))?
        .to_string();
    let start = a["start_date"]
        .as_str()
        .and_then(crate::csv::parse_date)
        .unwrap_or(start);
    let end = a["end_date"]
        .as_str()
        .and_then(crate::csv::parse_date)
        .unwrap_or(end);
    let tokens = Tokens {
        access_token: a["access_token"].as_str().unwrap_or("").into(),
        refresh_token: a["refresh_token"].as_str().unwrap_or("").into(),
        expires_at: a["token_expires_at"]
            .as_str()
            .and_then(|s| {
                time::PrimitiveDateTime::parse(
                    s.split('.').next().unwrap_or(s),
                    time::macros::format_description!(
                        "[year]-[month]-[day]T[hour]:[minute]:[second]"
                    ),
                )
                .ok()
            })
            .unwrap_or(time::macros::datetime!(1970-01-01 00:00:00)),
        email: None,
    };
    let token = oauth.fresh_access_token(&tokens).await?;
    let resume_dataset = a["resume_from_dataset"].as_str().map(str::to_string);
    let resume_offset = a["resume_from_offset"].as_u64().unwrap_or(0);
    let city: &CityLookup = &|_, _| None;
    let client = http();
    let mut reports = full_report();
    if let Some(ds) = &resume_dataset {
        let skip = reports.iter().position(|r| r.dataset == ds).unwrap_or(0);
        reports.drain(..skip);
    }
    for r in reports {
        let table = tables::by_name(r.dataset).expect("known dataset");
        let mut offset = if resume_dataset.as_deref() == Some(r.dataset) {
            resume_offset
        } else {
            0
        };
        let mut attempt = 1;
        loop {
            let body = request_body(&r, &property, start, end, offset);
            match fetch_page(&client, &token, &property, &body, offset).await {
                Ok((rows, count)) => {
                    attempt = 1;
                    let mapped: Vec<_> = rows
                        .iter()
                        .map(|row| map_row(r.dataset, row, city))
                        .collect::<anyhow::Result<Vec<_>>>()?
                        .into_iter()
                        .flatten()
                        .collect();
                    copy_rows(pool, table, site_id, import_id, &mapped).await?;
                    if count == 0 || offset + PER_PAGE >= count {
                        break;
                    }
                    offset += PER_PAGE;
                }
                Err(FetchError::Recoverable(_)) if attempt < 5 => {
                    // CE: up to 5 attempts, sleeping 10 s * attempt between them
                    tokio::time::sleep(std::time::Duration::from_secs(10 * attempt)).await;
                    attempt += 1;
                }
                Err(FetchError::Recoverable(at) | FetchError::RateLimited(at)) => {
                    let mut args = a.clone();
                    args["resume_from_dataset"] = r.dataset.into();
                    args["resume_from_offset"] = at.into();
                    pl_db::jobs::enqueue(
                        pool,
                        Enqueue::new(import::IMPORT_QUEUE, import::IMPORT_WORKER, args)
                            .max_attempts(3)
                            .at(time::OffsetDateTime::now_utc() + time::Duration::minutes(65)),
                    )
                    .await?;
                    import::set_status(pool, import_id, "pending").await?;
                    return Ok(ImportOutcome::Resumed);
                }
                Err(FetchError::Other(e)) => return Err(e),
            }
        }
    }
    Ok(ImportOutcome::Done(Some((start, end))))
}

/// Writes the GA4 request body to `w` (debug helper for the CLI).
pub fn dump_requests<W: Write>(
    mut w: W,
    property: &str,
    start: Date,
    end: Date,
) -> std::io::Result<()> {
    for r in full_report() {
        writeln!(w, "{}", request_body(&r, property, start, end, 0))?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> Option<Value> {
        let p = concat!(env!("CARGO_MANIFEST_DIR"), "/../../fixtures");
        let s = std::fs::read_to_string(format!("{p}/ga4_report_{name}.json")).ok()?;
        Some(serde_json::from_str(&s).unwrap())
    }

    #[test]
    fn maps_upstream_fixtures() {
        // Upstream CE's GA4 report fixtures, vendored in fixtures/.
        let Some(v) = fixture("imported_visitors") else {
            return;
        };
        let (rows, _) = parse_report(&v).unwrap();
        assert!(!rows.is_empty());
        for ds in [
            "imported_visitors",
            "imported_sources",
            "imported_pages",
            "imported_entry_pages",
            "imported_custom_events",
            "imported_locations",
            "imported_devices",
            "imported_browsers",
            "imported_operating_systems",
        ] {
            let v = fixture(ds).unwrap();
            let (rows, _) = parse_report(&v).unwrap();
            let t = tables::by_name(ds).unwrap();
            for r in &rows {
                if let Some((cells, _)) = map_row(ds, r, &|_, _| None).unwrap() {
                    assert_eq!(cells.len(), t.columns.len(), "{ds}");
                }
            }
        }
    }

    #[test]
    fn small_mappings() {
        assert_eq!(capitalize("mobile"), "Mobile");
        assert_eq!(capitalize("smart tv"), "Smart tv");
        assert_eq!(uri_path("/a/b?x=1#y"), "/a/b");
        assert_eq!(parse_source("(direct)"), "");
        assert_eq!(parse_source("google"), "Google");
        assert_eq!(
            form_encode(IMPORT_SCOPE),
            "email+https%3A%2F%2Fwww.googleapis.com%2Fauth%2Fanalytics.readonly"
        );
    }
}
