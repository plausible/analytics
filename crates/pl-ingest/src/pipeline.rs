//! Zero-allocation-hot-path ingestion pipeline (`Plausible.Ingestion.Event.build_and_buffer/2`).
//!
//! Writes `events_v2_raw` COPY TSV rows directly into `WriterHandle` using compact interned
//! `Sym` handles and sharded 96-byte `CompactSession` slots (zero `Box<Event>` / `Box<Session>`
//! heap clones per request!).

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, RwLock};

use pl_core::Site;
use pl_db::copy::{
    push_i16, push_i32, push_i64, push_nullable_text_array, push_text, push_timestamp_unix,
};
use pl_db::writer::WriterHandle;

use crate::channel::{channel_code, channel_str, get_channel};
use crate::geo::{CompactLocation, Geo};
use crate::intern::Interner;
use crate::request::Request;
use crate::sessions::{
    click_id_code, click_id_str, CompactSession, IncomingEventAttrs, SessionOutcome, SessionStore,
};
use crate::ua_fast::screen_size_str;
use crate::{source, ua, user_id};

pub type SiteMap = Arc<RwLock<HashMap<String, Site>>>;

pub struct Salts {
    pub current: Vec<u8>,
    pub previous: Option<Vec<u8>>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DropReason {
    NotFound,
    Bot,
    DcIp,
    ThreatIp,
    SiteIpBlocklist,
    SiteCountryBlocklist,
    SitePageBlocklist,
    SiteHostnameAllowlist,
    NoSessionForEngagement,
}

pub struct Outcome {
    pub buffered: usize,
    pub dropped: Vec<DropReason>,
}

pub struct Ingestor {
    pub sites: SiteMap,
    pub salts: RwLock<Salts>,
    pub sessions: Arc<SessionStore>,
    pub writer: WriterHandle,
    pub geo: Geo,
    /// Region/city ids already queued for `location_data` in this process.
    pub places_seen: Mutex<HashSet<String>>,
}

const CLICK_ID_PARAMS: [&str; 6] = ["gclid", "gbraid", "wbraid", "msclkid", "fbclid", "twclid"];

impl Ingestor {
    pub fn ingest(
        &self,
        req: &Request,
        user_agent: &str,
        remote_ip: &str,
        country_override: Option<&str>,
        ip_type: Option<&str>,
    ) -> Outcome {
        let mut out = Outcome {
            buffered: 0,
            dropped: Vec::new(),
        };

        if matches!(ip_type, Some("dc_ip" | "threat_ip")) {
            let reason = if ip_type == Some("dc_ip") {
                DropReason::DcIp
            } else {
                DropReason::ThreatIp
            };
            for _ in &req.domains {
                out.dropped.push(reason);
            }
            return out;
        }

        let ua_parsed = ua::parse_compact(user_agent);
        if ua_parsed.is_bot {
            for _ in &req.domains {
                out.dropped.push(DropReason::Bot);
            }
            return out;
        }

        let intern = Interner::global();

        // GeoIP lookup (zero-mmap `pread` + 48 KB cache)
        let loc: CompactLocation = if let Some(cc) = country_override
            .map(str::trim)
            .filter(|c| c.len() == 2 && c.bytes().all(|b| b.is_ascii_alphabetic()))
        {
            let mut up = [0u8; 2];
            up[0] = cc.as_bytes()[0].to_ascii_uppercase();
            up[1] = cc.as_bytes()[1].to_ascii_uppercase();
            // SAFETY: ASCII uppercase bytes
            let cc_str = unsafe { std::str::from_utf8_unchecked(&up) };
            CompactLocation {
                country_code: intern.intern(cc_str),
                ..CompactLocation::default()
            }
        } else if let Some((c_loc, new_reg, new_city)) = self.geo.lookup_compact(remote_ip) {
            if new_reg.is_some() || new_city.is_some() {
                let mut seen = self.places_seen.lock().unwrap();
                if seen.len() < 8192 {
                    if let Some((code, name)) = new_reg {
                        if seen.insert(code.clone()) {
                            self.writer.push_place("subdivision", code, name);
                        }
                    }
                    if let Some((cid, name)) = new_city {
                        let key = cid.to_string();
                        if seen.insert(key.clone()) {
                            self.writer.push_place("city", key, name);
                        }
                    }
                }
            }
            c_loc
        } else {
            CompactLocation::default()
        };

        let (referrer_str, referrer_source_str) = source::resolve_both(req);
        let click_id_str_val = CLICK_ID_PARAMS
            .iter()
            .copied()
            .find(|k| req.query_param(k).is_some())
            .unwrap_or("");
        let utm_medium_str = req
            .query_param("utm_medium")
            .unwrap_or_else(|| if !click_id_str_val.is_empty() { "cpc" } else { "" });
        let utm_source_str = req.query_param("utm_source").unwrap_or("");
        let utm_campaign_str = req.query_param("utm_campaign").unwrap_or("");
        let utm_content_str = req.query_param("utm_content").unwrap_or("");
        let utm_term_str = req.query_param("utm_term").unwrap_or("");

        let channel_name = get_channel(
            &referrer_source_str,
            utm_medium_str,
            utm_campaign_str,
            utm_source_str,
            click_id_str_val,
        );
        let ch_code = channel_code(channel_name);
        let cid_code = click_id_code(click_id_str_val);

        let now_unix = time::OffsetDateTime::now_utc().unix_timestamp();

        // Intern request strings once (most hit shared read lock with 0 allocs!)
        let hostname_sym = intern.intern(&req.hostname);
        let pathname_sym = intern.intern(&req.pathname);
        let referrer_sym = intern.intern(&referrer_str);
        let referrer_source_sym = intern.intern(&referrer_source_str);
        let utm_medium_sym = intern.intern(utm_medium_str);
        let utm_source_sym = intern.intern(utm_source_str);
        let utm_campaign_sym = intern.intern(utm_campaign_str);
        let utm_content_sym = intern.intern(utm_content_str);
        let utm_term_sym = intern.intern(utm_term_str);

        let (meta_keys, meta_values): (Vec<String>, Vec<String>) = if req.props.is_empty() {
            (Vec::new(), Vec::new())
        } else {
            req.props
                .iter()
                .map(|(k, v)| (k.clone(), v.clone()))
                .unzip()
        };
        let entry_meta_slice = (!meta_keys.is_empty())
            .then_some((meta_keys.as_slice(), meta_values.as_slice()));

        let is_pageview = req.event_name == "pageview";
        let is_engagement = req.event_name == "engagement";

        for domain in &req.domains {
            let site_info = {
                let map = self.sites.read().unwrap();
                map.get(domain).map(|s| (s.id, s.shields.clone()))
            };
            let Some((site_id, shields)) = site_info else {
                out.dropped.push(DropReason::NotFound);
                continue;
            };

            if !shields.is_empty() {
                if !shields.hostname_allowed(&req.hostname) {
                    out.dropped.push(DropReason::SiteHostnameAllowlist);
                    continue;
                }
                if shields.page_blocked(&req.pathname) {
                    out.dropped.push(DropReason::SitePageBlocklist);
                    continue;
                }
                if shields.ip_blocked(remote_ip) {
                    out.dropped.push(DropReason::SiteIpBlocklist);
                    continue;
                }
                let cc_blocked = intern.with_str(loc.country_code, |cc| shields.country_blocked(cc));
                if cc_blocked {
                    out.dropped.push(DropReason::SiteCountryBlocklist);
                    continue;
                }
            }

            let (uid, prev_uid) = {
                let salts = self.salts.read().unwrap();
                let gen = |s: &[u8]| {
                    user_id::generate(s, user_agent, remote_ip, domain, &req.hostname)
                };
                (gen(&salts.current), salts.previous.as_deref().map(gen))
            };

            let incoming = IncomingEventAttrs {
                site_id,
                user_id: uid,
                prev_user_id: prev_uid,
                now_unix,
                is_pageview,
                is_engagement,
                interactive: req.interactive,
                hostname: hostname_sym,
                pathname: pathname_sym,
                referrer: referrer_sym,
                referrer_source: referrer_source_sym,
                click_id: cid_code,
                utm_medium: utm_medium_sym,
                utm_source: utm_source_sym,
                utm_campaign: utm_campaign_sym,
                utm_content: utm_content_sym,
                utm_term: utm_term_sym,
                country_code: loc.country_code,
                subdiv1: loc.subdivision1_code,
                subdiv2: loc.subdivision2_code,
                city_geoname_id: loc.city_geoname_id,
                screen_size: ua_parsed.screen_size,
                os: ua_parsed.os,
                os_ver: ua_parsed.os_version,
                browser: ua_parsed.browser,
                browser_ver: ua_parsed.browser_version,
                channel: ch_code,
            };

            let active_sess = match self
                .sessions
                .on_event(&incoming, entry_meta_slice, Some(&self.writer))
            {
                SessionOutcome::Active(s) => s,
                SessionOutcome::NoSessionForEngagement => {
                    out.dropped.push(DropReason::NoSessionForEngagement);
                    continue;
                }
            };

            // Direct-to-COPY serialization straight into the event byte buffer!
            intern.read_batch(|ir| {
                self.writer.push_event_with(|buf| {
                    encode_event_copy_row(
                        buf,
                        site_id,
                        now_unix,
                        &active_sess,
                        req,
                        &meta_keys,
                        &meta_values,
                        &ir,
                    );
                });
            });
            out.buffered += 1;
        }
        out
    }
}

/// Encodes one `events_v2_raw` row directly into `buf` (matching `pl_db::writer::EVENT_COLS`).
/// Events inherit session attributes (port of `ClickhouseEventV2.merge_session/2`).
#[allow(clippy::too_many_arguments)]
#[inline]
fn encode_event_copy_row(
    buf: &mut Vec<u8>,
    site_id: i64,
    now_unix: i64,
    s: &CompactSession,
    req: &Request,
    meta_keys: &[String],
    meta_values: &[String],
    intern: &crate::intern::InternRead<'_>,
) {
    push_i64(buf, site_id);
    buf.push(b'\t');
    push_timestamp_unix(buf, now_unix);
    buf.push(b'\t');
    push_i64(buf, s.user_id);
    buf.push(b'\t');
    push_i64(buf, s.session_id);
    buf.push(b'\t');
    push_i32(buf, s.city_geoname_id);
    buf.push(b'\t');
    push_i64(buf, req.engagement_time);
    buf.push(b'\t');
    push_i16(buf, req.scroll_depth);
    buf.push(b'\t');
    push_text(buf, &req.event_name);
    buf.push(b'\t');
    push_text(buf, &req.hostname);
    buf.push(b'\t');
    push_text(buf, &req.pathname);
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
    push_nullable_text_array(buf, meta_keys);
    buf.push(b'\t');
    push_nullable_text_array(buf, meta_values);
    buf.push(b'\n');
}
