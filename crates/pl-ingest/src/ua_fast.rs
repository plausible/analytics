//! Tier-0 zero-allocation fast-path User-Agent parser + Tier-1 12 KB compact cache.
//!
//! Matches Plausible CE / Matomo device-detector 6.3.2 output identically for mainstream
//! vanilla browsers (Chrome, Safari, Firefox, Edge on Windows, Mac, Linux, iOS, iPadOS, Android)
//! and common bots, avoiding loading the 10 MB Matomo regex/Aho-Corasick database at all
//! unless an uncommon or exotic UA arrives.

use std::sync::Mutex;

use crate::intern::{hash64, Interner, Sym};

pub const SCREEN_NONE: u8 = 0;
pub const SCREEN_DESKTOP: u8 = 1;
pub const SCREEN_MOBILE: u8 = 2;
pub const SCREEN_TABLET: u8 = 3;

#[inline]
pub fn screen_size_str(code: u8) -> &'static str {
    match code {
        SCREEN_DESKTOP => "Desktop",
        SCREEN_MOBILE => "Mobile",
        SCREEN_TABLET => "Tablet",
        _ => "",
    }
}

#[inline]
pub fn screen_size_code(s: &str) -> u8 {
    match s {
        "Desktop" => SCREEN_DESKTOP,
        "Mobile" => SCREEN_MOBILE,
        "Tablet" => SCREEN_TABLET,
        _ => SCREEN_NONE,
    }
}

/// Compact interned UA parse result (10 bytes, `Copy`, zero heap allocations).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct CompactUa {
    pub browser: Sym,
    pub browser_version: Sym,
    pub os: Sym,
    pub os_version: Sym,
    pub screen_size: u8,
    pub is_bot: bool,
}

impl CompactUa {
    pub fn bot() -> Self {
        Self {
            is_bot: true,
            ..Self::default()
        }
    }
}

const UA_CACHE_SIZE: usize = 512; // 512 * 32 bytes = 16 KB total!

#[derive(Clone, Copy, Default)]
struct UaCacheSlot {
    h1: u64,
    h2: u64,
    len: u16,
    ua: CompactUa,
}

pub struct CompactUaCache {
    slots: Vec<UaCacheSlot>,
}

impl CompactUaCache {
    pub const fn new() -> Self {
        Self { slots: Vec::new() }
    }

    #[inline]
    fn hashes(ua: &str) -> (u64, u64, u16) {
        let b = ua.as_bytes();
        let h1 = hash64(b);
        // Secondary hash seeded differently to prevent collisions without storing the string.
        let mut h2: u64 = 0x9e37_79b9_7f4a_7c15 ^ (b.len() as u64);
        for &c in b {
            h2 = h2.wrapping_mul(0x517c_c1b7_2722_0a95) ^ (c as u64);
        }
        let h1 = if h1 == 0 { 1 } else { h1 };
        (h1, h2, b.len().min(u16::MAX as usize) as u16)
    }

    #[inline]
    pub fn get(&self, ua: &str) -> Option<CompactUa> {
        if self.slots.is_empty() {
            return None;
        }
        let (h1, h2, len) = Self::hashes(ua);
        let s = self.slots[(h1 as usize) & (UA_CACHE_SIZE - 1)];
        (s.h1 == h1 && s.h2 == h2 && s.len == len).then_some(s.ua)
    }

    #[inline]
    pub fn put(&mut self, ua: &str, val: CompactUa) {
        if self.slots.is_empty() {
            self.slots = vec![UaCacheSlot::default(); UA_CACHE_SIZE];
        }
        let (h1, h2, len) = Self::hashes(ua);
        self.slots[(h1 as usize) & (UA_CACHE_SIZE - 1)] = UaCacheSlot {
            h1,
            h2,
            len,
            ua: val,
        };
    }
}

pub static UA_CACHE: Mutex<CompactUaCache> = Mutex::new(CompactUaCache::new());

/// Any token that indicates a non-vanilla browser fork, in-app webview, exotic OS, tablet/TV,
/// or potential bot -> decline fast path and fall back to full Matomo 6.3.2 database.
const DISQUALIFIERS: &[&str] = &[
    "OPR/",
    "Opera",
    "SamsungBrowser",
    "Vivaldi",
    "Brave",
    "UCBrowser",
    "YaBrowser",
    "DuckDuckGo",
    "FxiOS",
    "CriOS",
    "EdgiOS",
    "EdgA/",
    "Edg/", // handled explicitly below only for Windows/Mac/Linux desktop
    "Edge/",
    "FBAN",
    "FBAV",
    "FB_IAB",
    "Instagram",
    "Line/",
    "MicroMessenger",
    "WhatsApp",
    "Snapchat",
    "TikTok",
    "Bytedance",
    "Electron",
    "; wv)",
    "wv)",
    "WebView",
    "Puffin",
    "MiuiBrowser",
    "HuaweiBrowser",
    "VivoBrowser",
    "QQBrowser",
    "baidubox",
    "Sogou",
    "Maxthon",
    "Silk/",
    "Kindle",
    "CrOS",
    "Ubuntu",
    "Fedora",
    "FreeBSD",
    "OpenBSD",
    "PlayStation",
    "Xbox",
    "Nintendo",
    "Tizen",
    "HarmonyOS",
    "KaiOS",
    "SmartTV",
    "HbbTV",
    "Tablet",
    "iPod",
    "Dalvik",
    "CFNetwork",
    "PhantomJS",
    "Selenium",
    "Puppeteer",
    "Playwright",
    "Lighthouse",
    "Waterfox",
    "PaleMoon",
    "SeaMonkey",
    "Focus/",
    "Klar/",
    "GSA/",
    "Naver",
    "Whale/",
    "Yandex",
    "Coc_Coc",
    "Ecosia",
    "Qwant",
    "Aloha",
    "K-Meleon",
    "Midori",
    "Epiphany",
    "Konqueror",
    "Falkon",
    "Ghostery",
    "Kiwi",
    "Phoenix",
    "HeyTap",
    "XiaoMi",
    "OPPO",
    "MZ-",
    "sprd-",
    "Oculus",
    "Quest",
    "AppleTV",
    "Roku",
    "Chromecast",
    "bot",
    "Bot",
    "BOT",
    "crawl",
    "Crawl",
    "spider",
    "Spider",
    "slurp",
    "Slurp",
    "curl",
    "wget",
    "python",
    "Python",
    "Java/",
    "okhttp",
    "Go-http",
    "Scrapy",
    "Apache-HttpClient",
    "facebookexternalhit",
    "LinkedInBot",
    "Slackbot",
    "Discordbot",
    "WhatsApp",
    "TelegramBot",
    "Twitterbot",
    "bingpreview",
    "BingPreview",
    "Headless",
];

/// Fast major.minor extractor into a stack buffer (e.g. `"131.0.0.0"` -> `"131.0"`,
/// `"15"` -> `"15"`, `"18_1_2"` -> `"18.1"`).
fn extract_major_minor<'a>(s: &str, out: &'a mut [u8; 24]) -> &'a str {
    let mut n = 0usize;
    let mut dots = 0u8;
    for b in s.bytes() {
        if b.is_ascii_digit() {
            if n < out.len() {
                out[n] = b;
                n += 1;
            }
        } else if b == b'.' || b == b'_' {
            dots += 1;
            if dots >= 2 {
                break;
            }
            if n < out.len() {
                out[n] = b'.';
                n += 1;
            }
        } else {
            break;
        }
    }
    while n > 0 && out[n - 1] == b'.' {
        n -= 1;
    }
    // SAFETY: only ASCII digits and '.' written.
    unsafe { std::str::from_utf8_unchecked(&out[..n]) }
}

fn after<'a>(haystack: &'a str, needle: &str) -> Option<&'a str> {
    let i = haystack.find(needle)?;
    Some(&haystack[i + needle.len()..])
}

/// Attempts zero-allocation fast-path parsing of standard browser UAs.
/// Returns `None` for any ambiguous/exotic UA so Tier-2 Matomo 6.3.2 handles it identically.
pub fn try_parse_fast(ua: &str) -> Option<CompactUa> {
    if ua.is_empty() || ua.len() > 512 {
        return None;
    }
    // Fast obvious bots (verified against Matomo 6.3.2).
    if ua.contains("Googlebot/")
        || ua.contains("bingbot/")
        || ua.contains("HeadlessChrome/")
        || ua.contains("Baiduspider")
        || ua.contains("YandexBot")
        || ua.contains("DuckDuckBot")
        || ua.contains("AhrefsBot")
        || ua.contains("SemrushBot")
    {
        return Some(CompactUa::bot());
    }

    if !ua.starts_with("Mozilla/5.0 (") {
        return None;
    }

    let is_edge = ua.contains(" Edg/");
    for &tok in DISQUALIFIERS {
        if tok == "Edg/" && is_edge {
            continue;
        }
        if ua.contains(tok) {
            return None;
        }
    }

    // Parse OS + screen size from the parenthesized system section.
    let close_paren = ua.find(')')?;
    let sys = &ua["Mozilla/5.0 (".len()..close_paren];
    let rest = &ua[close_paren + 1..];

    let mut os_ver_buf = [0u8; 24];
    let (os, os_ver, screen): (&str, &str, u8) = if let Some(nt) = after(sys, "Windows NT ") {
        let mut raw = [0u8; 24];
        let v = extract_major_minor(nt, &mut raw);
        let mapped = match v {
            "10.0" => "10",
            "6.3" => "8.1",
            "6.2" => "8",
            "6.1" => "7",
            _ => return None,
        };
        ("Windows", mapped, SCREEN_DESKTOP)
    } else if sys.starts_with("Macintosh; Intel Mac OS X ") {
        let v_raw = &sys["Macintosh; Intel Mac OS X ".len()..];
        let v = extract_major_minor(v_raw, &mut os_ver_buf);
        if v.is_empty() {
            return None;
        }
        ("Mac", v, SCREEN_DESKTOP)
    } else if sys.starts_with("iPhone; CPU iPhone OS ") {
        let v_raw = &sys["iPhone; CPU iPhone OS ".len()..];
        let v = extract_major_minor(v_raw, &mut os_ver_buf);
        if v.is_empty() {
            return None;
        }
        ("iOS", v, SCREEN_MOBILE)
    } else if sys.starts_with("iPad; CPU OS ") {
        let v_raw = &sys["iPad; CPU OS ".len()..];
        let v = extract_major_minor(v_raw, &mut os_ver_buf);
        let major: u32 = v.split('.').next()?.parse().ok()?;
        let os_name = if major >= 13 { "iPadOS" } else { "iOS" };
        (os_name, v, SCREEN_TABLET)
    } else if sys.starts_with("X11; Linux x86_64") || sys.starts_with("X11; Linux i686") || sys.starts_with("X11; Linux aarch64") {
        ("GNU/Linux", "", SCREEN_DESKTOP)
    } else if let Some(av) = after(sys, "Linux; Android ") {
        // Android mobile only when `Mobile Safari/` is present and not a tablet model.
        if !rest.contains(" Mobile Safari/") {
            return None;
        }
        let v = extract_major_minor(av, &mut os_ver_buf);
        if v.is_empty() {
            return None;
        }
        ("Android", v, SCREEN_MOBILE)
    } else {
        return None;
    };

    // Parse browser + version from `rest`.
    let mut br_ver_buf = [0u8; 24];
    let (browser, br_ver): (&str, &str) = if is_edge {
        if screen != SCREEN_DESKTOP {
            return None;
        }
        let ev = after(rest, " Edg/")?;
        let v = extract_major_minor(ev, &mut br_ver_buf);
        if v.is_empty() {
            return None;
        }
        ("Microsoft Edge", v)
    } else if let Some(cv) = after(rest, " Chrome/") {
        if !rest.contains(" Safari/") {
            return None;
        }
        let v = extract_major_minor(cv, &mut br_ver_buf);
        if v.is_empty() {
            return None;
        }
        ("Chrome", v)
    } else if let Some(fv) = after(rest, " Firefox/") {
        if !rest.contains(" Gecko/") {
            return None;
        }
        let v = extract_major_minor(fv, &mut br_ver_buf);
        if v.is_empty() {
            return None;
        }
        ("Firefox", v)
    } else if let Some(vv) = after(rest, " Version/") {
        if !rest.contains(" Safari/") {
            return None;
        }
        let v = extract_major_minor(vv, &mut br_ver_buf);
        if v.is_empty() {
            return None;
        }
        ("Safari", v)
    } else {
        return None;
    };

    let intern = Interner::global();
    Some(CompactUa {
        browser: intern.intern(browser),
        browser_version: intern.intern(br_ver),
        os: intern.intern(os),
        os_version: intern.intern(os_ver),
        screen_size: screen,
        is_bot: false,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fast_matches_matomo_on_mainstream_agents() {
        let samples = [
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Safari/605.1.15",
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.1 Mobile/15E148 Safari/604.1",
            "Mozilla/5.0 (iPad; CPU OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1",
            "Mozilla/5.0 (X11; Linux x86_64; rv:133.0) Gecko/20100101 Firefox/133.0",
            "Mozilla/5.0 (Linux; Android 15; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36",
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36 Edg/120.0.0.0",
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.6099.71 Safari/537.36",
            "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)",
            "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) HeadlessChrome/120.0.0.0 Safari/537.36",
        ];
        let intern = Interner::global();
        for ua in samples {
            let fast = try_parse_fast(ua).unwrap_or_else(|| panic!("expected fast match for {ua}"));
            let full = crate::ua::parse_uncached(ua);
            assert_eq!(fast.is_bot, full.is_bot, "is_bot mismatch for {ua}");
            if !fast.is_bot {
                assert_eq!(intern.resolve_owned(fast.browser), full.browser, "browser mismatch for {ua}");
                assert_eq!(intern.resolve_owned(fast.browser_version), full.browser_version, "browser_version mismatch for {ua}");
                assert_eq!(intern.resolve_owned(fast.os), full.os, "os mismatch for {ua}");
                assert_eq!(intern.resolve_owned(fast.os_version), full.os_version, "os_version mismatch for {ua}");
                assert_eq!(screen_size_str(fast.screen_size), full.screen_size, "screen_size mismatch for {ua}");
            }
        }
    }
}
