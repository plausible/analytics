//! Port of `Plausible.Ingestion.Acquisition.get_channel/5` with zero-alloc fast paths and
//! compact 1-byte channel IDs.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

pub const CHANNELS: [&str; 18] = [
    "Direct",                    // 0
    "Organic Search",            // 1
    "Paid Search",               // 2
    "Organic Social",            // 3
    "Paid Social",               // 4
    "Organic Video",             // 5
    "Paid Video",                // 6
    "Organic Shopping",          // 7
    "Paid Shopping",             // 8
    "Display",                   // 9
    "Cross-network",             // 10
    "Paid Other",                // 11
    "AI Assistants",             // 12
    "Email",                     // 13
    "Affiliates",                // 14
    "Audio",                     // 15
    "SMS",                       // 16
    "Mobile Push Notifications", // 17
];
pub const CHANNEL_REFERRAL: u8 = 18;

#[inline]
pub fn channel_str(code: u8) -> &'static str {
    if code == CHANNEL_REFERRAL {
        "Referral"
    } else {
        CHANNELS.get(code as usize).copied().unwrap_or("Direct")
    }
}

#[inline]
pub fn channel_code(name: &str) -> u8 {
    match name {
        "Direct" => 0,
        "Organic Search" => 1,
        "Paid Search" => 2,
        "Organic Social" => 3,
        "Paid Social" => 4,
        "Organic Video" => 5,
        "Paid Video" => 6,
        "Organic Shopping" => 7,
        "Paid Shopping" => 8,
        "Display" => 9,
        "Cross-network" => 10,
        "Paid Other" => 11,
        "AI Assistants" => 12,
        "Email" => 13,
        "Affiliates" => 14,
        "Audio" => 15,
        "SMS" => 16,
        "Mobile Push Notifications" => 17,
        "Referral" => CHANNEL_REFERRAL,
        _ => 0,
    }
}

pub const CUSTOM_SOURCE_CATEGORIES: &[(&str, &str)] = &[
    ("hacker news", "SOURCE_CATEGORY_SOCIAL"),
    ("yahoo!", "SOURCE_CATEGORY_SEARCH"),
    ("gmail", "SOURCE_CATEGORY_EMAIL"),
    ("telegram", "SOURCE_CATEGORY_SOCIAL"),
    ("slack", "SOURCE_CATEGORY_SOCIAL"),
    ("producthunt", "SOURCE_CATEGORY_SOCIAL"),
    ("github", "SOURCE_CATEGORY_SOCIAL"),
    ("steamcommunity.com", "SOURCE_CATEGORY_SOCIAL"),
    ("statics.teams.cdn.office.net", "SOURCE_CATEGORY_SOCIAL"),
    ("vkontakte", "SOURCE_CATEGORY_SOCIAL"),
    ("threads", "SOURCE_CATEGORY_SOCIAL"),
    ("ecosia", "SOURCE_CATEGORY_SEARCH"),
    ("kagi", "SOURCE_CATEGORY_SEARCH"),
    ("brave", "SOURCE_CATEGORY_SEARCH"),
    ("temu.com", "SOURCE_CATEGORY_SHOPPING"),
    ("discord", "SOURCE_CATEGORY_SOCIAL"),
    ("sogou", "SOURCE_CATEGORY_SEARCH"),
    ("microsoft teams", "SOURCE_CATEGORY_SOCIAL"),
    ("bluesky", "SOURCE_CATEGORY_SOCIAL"),
    ("mastodon", "SOURCE_CATEGORY_SOCIAL"),
    ("chatgpt", "SOURCE_CATEGORY_AI_ASSISTANTS"),
    ("claude", "SOURCE_CATEGORY_AI_ASSISTANTS"),
    ("phind", "SOURCE_CATEGORY_AI_ASSISTANTS"),
    ("deepseek", "SOURCE_CATEGORY_AI_ASSISTANTS"),
    ("microsoft copilot", "SOURCE_CATEGORY_AI_ASSISTANTS"),
    ("grok", "SOURCE_CATEGORY_AI_ASSISTANTS"),
    ("google gemini", "SOURCE_CATEGORY_AI_ASSISTANTS"),
    ("perplexity", "SOURCE_CATEGORY_AI_ASSISTANTS"),
    ("x (twitter)", "SOURCE_CATEGORY_SOCIAL"),
];

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Cat {
    Search,
    Shopping,
    Social,
    Video,
    Email,
    Ai,
}

struct Db {
    categories: HashMap<Box<str>, Cat>,
    paid_sources: Vec<Box<str>>,
}

fn find_data_file(name: &str) -> Option<PathBuf> {
    if let Ok(dir) = std::env::var("PL_DATA_DIR") {
        let p = Path::new(&dir).join(name);
        if p.exists() {
            return Some(p);
        }
    }
    for base in [
        "/static/data",
        "crates/pl-ingest/data",
        concat!(env!("CARGO_MANIFEST_DIR"), "/data"),
    ] {
        let p = Path::new(base).join(name);
        if p.exists() {
            return Some(p);
        }
    }
    None
}

fn cat(s: &str) -> Option<Cat> {
    Some(match s {
        "SOURCE_CATEGORY_SEARCH" => Cat::Search,
        "SOURCE_CATEGORY_SHOPPING" => Cat::Shopping,
        "SOURCE_CATEGORY_SOCIAL" => Cat::Social,
        "SOURCE_CATEGORY_VIDEO" => Cat::Video,
        "SOURCE_CATEGORY_EMAIL" => Cat::Email,
        "SOURCE_CATEGORY_AI_ASSISTANTS" => Cat::Ai,
        _ => return None,
    })
}

pub fn source_categories() -> Vec<(String, &'static str)> {
    let mut map: HashMap<String, &'static str> = HashMap::new();
    if let Some(p) = find_data_file("ga4-source-categories.csv") {
        if let Ok(raw) = std::fs::read_to_string(p) {
            for line in raw.lines() {
                if let Some((s, c)) = line.split_once(',') {
                    let c_static = match c.trim() {
                        "SOURCE_CATEGORY_SEARCH" => "SOURCE_CATEGORY_SEARCH",
                        "SOURCE_CATEGORY_SHOPPING" => "SOURCE_CATEGORY_SHOPPING",
                        "SOURCE_CATEGORY_SOCIAL" => "SOURCE_CATEGORY_SOCIAL",
                        "SOURCE_CATEGORY_VIDEO" => "SOURCE_CATEGORY_VIDEO",
                        "SOURCE_CATEGORY_EMAIL" => "SOURCE_CATEGORY_EMAIL",
                        "SOURCE_CATEGORY_AI_ASSISTANTS" => "SOURCE_CATEGORY_AI_ASSISTANTS",
                        _ => continue,
                    };
                    map.insert(s.to_string(), c_static);
                }
            }
        }
    }
    for (s, c) in CUSTOM_SOURCE_CATEGORIES {
        map.insert((*s).to_string(), c);
    }
    let mut v: Vec<_> = map.into_iter().filter(|(_, c)| cat(c).is_some()).collect();
    v.sort();
    v
}

pub fn paid_sources() -> Vec<String> {
    let mut v: Vec<String> = Vec::new();
    if let Some(p) = find_data_file("custom_sources.json") {
        if let Ok(raw) = std::fs::read_to_string(p) {
            if let Ok(custom) = serde_json::from_str::<HashMap<String, String>>(&raw) {
                v.extend(
                    custom
                        .into_keys()
                        .filter(|k| k.ends_with("ads") || k.ends_with("ad")),
                );
            }
        }
    }
    v.push("adwords".into());
    v.sort();
    v.dedup();
    v
}

fn db() -> &'static Db {
    static DB: OnceLock<Db> = OnceLock::new();
    DB.get_or_init(|| Db {
        categories: source_categories()
            .into_iter()
            .filter_map(|(s, c)| Some((s.into_boxed_str(), cat(c)?)))
            .collect(),
        paid_sources: paid_sources().into_iter().map(String::into_boxed_str).collect(),
    })
}

fn paid_medium(m: &str) -> bool {
    m.contains("cp") || m == "ppc" || m == "retargeting" || m.starts_with("paid")
}

fn shopping_campaign(c: &str) -> bool {
    if c.contains("shopping") {
        return true;
    }
    let b = c.as_bytes();
    let mut i = 0;
    while let Some(pos) = c[i..].find("shop") {
        let at = i + pos;
        if at == 0 {
            return true;
        }
        let prev = b[at - 1];
        if !(prev.is_ascii_lowercase() && prev != b'e') {
            return true;
        }
        i = at + 1;
    }
    false
}

/// Zero-allocation fast path when no UTMs or click IDs are present (95%+ of traffic!).
#[inline]
fn fast_channel_no_utm(source: &str) -> Option<&'static str> {
    Some(match source {
        "" => "Direct",
        "Google" | "Bing" | "DuckDuckGo" | "Yahoo!" | "Yandex" | "Baidu" | "Ecosia" | "Brave"
        | "Kagi" | "Qwant" | "Startpage" | "Sogou" => "Organic Search",
        "Twitter" | "X (Twitter)" | "Facebook" | "Reddit" | "Hacker News" | "LinkedIn"
        | "GitHub" | "Instagram" | "Pinterest" | "Mastodon" | "Bluesky" | "Telegram"
        | "Discord" | "Slack" | "Product Hunt" | "Threads" | "TikTok" => "Organic Social",
        "YouTube" | "Vimeo" | "Twitch" => "Organic Video",
        "ChatGPT" | "Claude" | "Perplexity" | "Google Gemini" | "Microsoft Copilot"
        | "DeepSeek" | "Grok" | "Phind" => "AI Assistants",
        "Gmail" => "Email",
        _ => return None,
    })
}

/// Channel name for a session's acquisition attributes.
pub fn get_channel(
    source: &str,
    utm_medium: &str,
    utm_campaign: &str,
    utm_source: &str,
    click_id_param: &str,
) -> &'static str {
    if utm_medium.is_empty()
        && utm_campaign.is_empty()
        && utm_source.is_empty()
        && click_id_param.is_empty()
    {
        if let Some(ch) = fast_channel_no_utm(source) {
            return ch;
        }
    }

    let source = source.to_lowercase();
    let medium = utm_medium.to_lowercase();
    let campaign = utm_campaign.to_lowercase();
    let usource = utm_source.to_lowercase();
    let db = db();
    let category = db.categories.get(source.as_str()).copied();
    let is = |c: Cat| category == Some(c);
    let paid_source = db
        .paid_sources
        .binary_search_by(|s| s.as_ref().cmp(usource.as_str()))
        .is_ok();
    let email_tag = |s: &str| {
        ["email", "e-mail", "e_mail", "e mail", "newsletter"]
            .iter()
            .any(|t| s.contains(t))
    };
    let pm = paid_medium(&medium);
    if campaign.contains("cross-network") {
        "Cross-network"
    } else if ["display", "banner", "expandable", "interstitial", "cpm"].contains(&medium.as_str())
    {
        "Display"
    } else if (is(Cat::Shopping) || shopping_campaign(&campaign)) && pm {
        "Paid Shopping"
    } else if (is(Cat::Search) && (pm || paid_source))
        || (source == "google" && click_id_param == "gclid")
        || (source == "bing" && click_id_param == "msclkid")
    {
        "Paid Search"
    } else if is(Cat::Social) && (pm || paid_source) {
        "Paid Social"
    } else if is(Cat::Video) && (pm || paid_source) {
        "Paid Video"
    } else if pm {
        "Paid Other"
    } else if is(Cat::Shopping) || shopping_campaign(&campaign) {
        "Organic Shopping"
    } else if is(Cat::Social)
        || [
            "social",
            "social-network",
            "social-media",
            "sm",
            "social network",
            "social media",
        ]
        .contains(&medium.as_str())
    {
        "Organic Social"
    } else if is(Cat::Video) || medium.contains("video") {
        "Organic Video"
    } else if is(Cat::Ai) {
        "AI Assistants"
    } else if is(Cat::Search) {
        "Organic Search"
    } else if is(Cat::Email) || email_tag(&usource) || email_tag(&medium) {
        "Email"
    } else if medium == "affiliate" {
        "Affiliates"
    } else if medium == "audio" {
        "Audio"
    } else if usource == "sms" || medium == "sms" {
        "SMS"
    } else if medium.ends_with("push")
        || medium.contains("mobile")
        || medium.contains("notification")
        || source == "firebase"
    {
        "Mobile Push Notifications"
    } else if ["referral", "app", "link"].contains(&medium.as_str()) || !source.is_empty() {
        "Referral"
    } else {
        "Direct"
    }
}

#[cfg(test)]
mod tests {
    use super::get_channel as ch;
    #[test]
    fn channels() {
        assert_eq!(ch("", "", "", "", ""), "Direct");
        assert_eq!(ch("Google", "", "", "", ""), "Organic Search");
        assert_eq!(ch("Google", "", "", "", "gclid"), "Paid Search");
        assert_eq!(ch("Google", "cpc", "", "", ""), "Paid Search");
        assert_eq!(ch("Facebook", "", "", "", ""), "Organic Social");
        assert_eq!(ch("Facebook", "", "", "facebook_ad", ""), "Paid Social");
        assert_eq!(ch("ChatGPT", "", "", "", ""), "AI Assistants");
        assert_eq!(ch("", "email", "", "", ""), "Email");
        assert_eq!(ch("", "", "spring-shop", "", ""), "Organic Shopping");
        assert_eq!(ch("", "", "workshop", "", ""), "Direct");
        assert_eq!(ch("example.com", "", "", "", ""), "Referral");
        assert_eq!(ch("YouTube", "", "", "", ""), "Organic Video");
        assert_eq!(ch("", "display", "", "", ""), "Display");
        assert_eq!(ch("", "", "x-cross-network", "", ""), "Cross-network");
    }
}
