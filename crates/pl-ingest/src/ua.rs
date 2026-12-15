//! User-agent parsing: a port of the parts of UAInspector (Plausible's fork, branch
//! `sanitize-pre`) that `Plausible.Ingestion.Event.put_user_agent/2` reads, over the same
//! database CE v3.2.2 vendors in `priv/ua_inspector` (Matomo device-detector 6.3.2).
//! `scripts/gen_ua_db.py` compiles that YAML into `data/ua_db.txt.gz`.
//!
//! CE parses without client hints, so the client-hint paths are left out, and so is the
//! browser engine, which Plausible never stores.
//!
//! Memory: each database list gets one `RegexSet` prefilter (ASCII, case-insensitive), and
//! only the entries a user agent reaches are compiled as single regexes, on first use.
//! Patterns the `regex` crate cannot express (look-around, conditionals) are checked in
//! order with `fancy-regex`. Results are cached per user agent, as CE does.
//!
//! DIVERGENCE: Erlang's PCRE runs these patterns over bytes; the single regexes here run in
//! Unicode mode. User agents are ASCII in practice.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::pin::Pin;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use aho_corasick::{AhoCorasick, AhoCorasickKind, MatchKind};
use fancy_regex::Regex as FRegex;

use crate::intern::Interner;
use crate::ua_fast::{screen_size_code, screen_size_str, try_parse_fast, CompactUa, UA_CACHE};

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Ua {
    pub is_bot: bool,
    pub browser: String,
    pub browser_version: String,
    pub os: String,
    pub os_version: String,
    pub screen_size: String,
}

// ---------- database ----------

type S = &'static str;

/// An ordered list of patterns with a literal prefilter, built on first use.
struct List {
    pats: Vec<S>,
    index: OnceLock<Index>,
}

/// Every match of a pattern contains one of its literals (lowercased), so one Aho-Corasick
/// pass over the lowercased user agent names the patterns worth running. Patterns without
/// usable literals are always run.
struct Index {
    ac: Option<AhoCorasick>,
    /// literal id -> pattern indices: `owners[starts[id]..starts[id + 1]]`
    starts: Vec<u32>,
    owners: Vec<u32>,
    always: Vec<u32>,
}

/// `Util.Regex.build_regex/1`
fn wrap(p: &str) -> String {
    format!("(?:^|[^A-Z0-9_-]|[^A-Z0-9-]_|sprd-|MZ-)(?:{p})")
}

/// `Util.Regex.build_base_regex/1`
fn base(p: &str) -> Rx {
    Rx::new(&format!("(?:^|[^A-Z_-])(?:{p})")).expect("static regex")
}

/// Drops look-around groups, which turns a pattern into one that matches at least
/// everything the original does: a prefilter for patterns the `regex` crate can't run.
fn relax(p: &str) -> String {
    let b = p.as_bytes();
    let mut out = String::with_capacity(p.len());
    let mut i = 0;
    while i < b.len() {
        let rest = &p[i..];
        if rest.starts_with("(?=")
            || rest.starts_with("(?!")
            || rest.starts_with("(?<=")
            || rest.starts_with("(?<!")
        {
            // skip to the matching close paren
            let mut depth = 0;
            let mut in_class = false;
            let mut j = i;
            while j < b.len() {
                match b[j] {
                    b'\\' => j += 1,
                    b'[' if !in_class => in_class = true,
                    b']' if in_class => in_class = false,
                    b'(' if !in_class => depth += 1,
                    b')' if !in_class => {
                        depth -= 1;
                        if depth == 0 {
                            break;
                        }
                    }
                    _ => {}
                }
                j += 1;
            }
            i = j + 1;
            continue;
        }
        let c = rest.chars().next().unwrap();
        if c == '\\' {
            let n = rest[1..].chars().next().map(char::len_utf8).unwrap_or(0);
            out.push_str(&rest[..1 + n]);
            i += 1 + n;
            continue;
        }
        out.push(c);
        i += c.len_utf8();
    }
    out
}

const MAX_LITS: usize = 48;

/// Literals one of which every match of `p` contains, or `None` when there is no such
/// useful set (then the pattern is always run).
fn required_literals(p: &str) -> Option<Vec<Vec<u8>>> {
    use regex_syntax::hir::literal::{ExtractKind, Extractor};
    let hir = regex_syntax::ParserBuilder::new()
        .unicode(false)
        .utf8(false)
        .build()
        .parse(p)
        .or_else(|_| {
            regex_syntax::ParserBuilder::new()
                .unicode(false)
                .utf8(false)
                .build()
                .parse(&relax(p))
        })
        .ok()?;
    let mut best: Option<Vec<Vec<u8>>> = None;
    for prefix in [true, false] {
        let mut ex = Extractor::new();
        let kind = if prefix {
            ExtractKind::Prefix
        } else {
            ExtractKind::Suffix
        };
        ex.kind(kind).limit_class(10).limit_total(300);
        let seq = ex.extract(&hir);
        let Some(lits) = seq.literals() else { continue };
        if lits.is_empty() || lits.iter().any(|l| l.as_bytes().len() < 2) {
            continue;
        }
        // A prefix of a required prefix (or a suffix of a required suffix) is required too:
        // cut literals until a pattern has at most MAX_LITS, which keeps the automaton small.
        let mut v: Vec<Vec<u8>> = vec![];
        for len in [8, 6, 4, 3] {
            v = lits
                .iter()
                .map(|l| {
                    let b = l.as_bytes().to_ascii_lowercase();
                    let n = b.len().min(len);
                    if prefix {
                        b[..n].to_vec()
                    } else {
                        b[b.len() - n..].to_vec()
                    }
                })
                .collect();
            v.sort();
            v.dedup();
            if v.len() <= MAX_LITS {
                break;
            }
        }
        if v.len() > MAX_LITS {
            continue;
        }
        // longer (up to 4 bytes), then fewer literals
        let score = |v: &Vec<Vec<u8>>| {
            (
                v.iter().map(|l| l.len()).min().unwrap_or(0).min(4),
                usize::MAX - v.len(),
            )
        };
        if best.as_ref().is_none_or(|b| score(&v) > score(b)) {
            best = Some(v);
        }
    }
    best
}

type RxCacheEntry = ((usize, usize), Option<Arc<Rx>>);
static RX_CACHE: Mutex<Vec<RxCacheEntry>> = Mutex::new(Vec::new());

/// Compiled single regexes, bounded and cleared whenever `maybe_unload` drops the Matomo DB.
fn compiled(list: &List, i: usize) -> Option<Arc<Rx>> {
    let key = (list as *const List as usize, i);
    {
        let cache = RX_CACHE.lock().unwrap();
        if let Some((_, r)) = cache.iter().find(|(k, _)| *k == key) {
            return r.clone();
        }
    }
    let r = Rx::new(&wrap(list.pats[i])).map(Arc::new);
    let mut cache = RX_CACHE.lock().unwrap();
    if cache.len() >= 128 {
        cache.remove(0);
    }
    cache.push((key, r.clone()));
    r
}

impl List {
    fn new(pats: Vec<S>) -> Self {
        List {
            pats,
            index: OnceLock::new(),
        }
    }

    fn index(&self) -> &Index {
        self.index.get_or_init(|| {
            let mut lits: Vec<Vec<u8>> = vec![];
            let mut ids: HashMap<Vec<u8>, usize> = HashMap::new();
            let mut owners: Vec<Vec<u32>> = vec![];
            let mut always = vec![];
            for (i, p) in self.pats.iter().enumerate() {
                match required_literals(p) {
                    Some(ls) => {
                        for l in ls {
                            let id = *ids.entry(l.clone()).or_insert_with(|| {
                                lits.push(l);
                                owners.push(vec![]);
                                owners.len() - 1
                            });
                            if owners[id].last() != Some(&(i as u32)) {
                                owners[id].push(i as u32);
                            }
                        }
                    }
                    None => always.push(i as u32),
                }
            }
            let ac = if lits.is_empty() {
                None
            } else {
                AhoCorasick::builder()
                    .match_kind(MatchKind::Standard)
                    .kind(Some(AhoCorasickKind::ContiguousNFA))
                    .build(&lits)
                    .ok()
            };
            if ac.is_none() {
                always = (0..self.pats.len() as u32).collect();
            }
            let mut starts = Vec::with_capacity(owners.len() + 1);
            let mut flat = vec![];
            for o in &owners {
                starts.push(flat.len() as u32);
                flat.extend(o);
            }
            starts.push(flat.len() as u32);
            flat.shrink_to_fit();
            Index {
                ac,
                starts,
                owners: flat,
                always,
            }
        })
    }

    /// Indices that may match, in database order.
    fn candidates(&self, lower_ua: &[u8]) -> Vec<u32> {
        let ix = self.index();
        let mut c = ix.always.clone();
        if let Some(ac) = &ix.ac {
            for m in ac.find_overlapping_iter(lower_ua) {
                let id = m.pattern().as_usize();
                c.extend(&ix.owners[ix.starts[id] as usize..ix.starts[id + 1] as usize]);
            }
        }
        c.sort_unstable();
        c.dedup();
        c
    }

    fn is_match(&self, ua: &str) -> bool {
        self.candidates(ua.to_ascii_lowercase().as_bytes())
            .into_iter()
            .any(|i| compiled(self, i as usize).is_some_and(|r| r.is_match(ua)))
    }

    /// First matching pattern and its captures, as `Regex.run(_, capture: :all_but_first)`.
    fn first(&self, ua: &str) -> Option<(usize, Vec<String>)> {
        self.candidates(ua.to_ascii_lowercase().as_bytes())
            .into_iter()
            .find_map(|i| {
                let r = compiled(self, i as usize)?;
                Some((i as usize, r.run(ua)?))
            })
    }
}

/// A compiled pattern: `regex-lite` (small, no look-around) where it can, else `fancy-regex`.
enum Rx {
    Lite(regex_lite::Regex),
    Fancy(FRegex),
}

impl Rx {
    fn new(p: &str) -> Option<Rx> {
        if let Ok(r) = regex_lite::RegexBuilder::new(p)
            .case_insensitive(true)
            .build()
        {
            return Some(Rx::Lite(r));
        }
        match fancy_regex::RegexBuilder::new(&format!("(?i){p}"))
            .delegate_dfa_size_limit(64 << 10)
            .build()
        {
            Ok(r) => Some(Rx::Fancy(r)),
            Err(e) => {
                tracing::debug!("UA pattern skipped: {e}");
                None
            }
        }
    }

    fn is_match(&self, s: &str) -> bool {
        match self {
            Rx::Lite(r) => r.is_match(s),
            Rx::Fancy(r) => r.is_match(s).unwrap_or(false),
        }
    }

    /// Erlang `re` captures: groups up to the last one that took part, unset ones as "".
    fn run(&self, s: &str) -> Option<Vec<String>> {
        let groups: Vec<Option<&str>> = match self {
            Rx::Lite(r) => {
                let c = r.captures(s)?;
                (1..c.len()).map(|i| c.get(i).map(|m| m.as_str())).collect()
            }
            Rx::Fancy(r) => {
                let c = r.captures(s).ok()??;
                (1..c.len()).map(|i| c.get(i).map(|m| m.as_str())).collect()
            }
        };
        let last = groups
            .iter()
            .rposition(Option::is_some)
            .map_or(0, |i| i + 1);
        Some(
            groups[..last]
                .iter()
                .map(|g| g.unwrap_or("").to_string())
                .collect(),
        )
    }
}

struct Model {
    brand: Option<S>,
    device: Option<S>,
    model: Option<S>,
}

struct Device {
    brand: Option<S>,
    device: Option<S>,
    models: List,
    model_data: Vec<Model>,
}

#[derive(Default)]
struct DeviceList {
    list: List,
    entries: Vec<Device>,
}

impl Default for List {
    fn default() -> Self {
        List::new(vec![])
    }
}

#[derive(Default)]
struct Db {
    bots: List,
    clients: List,
    /// type, name, version
    client_data: Vec<(S, Option<S>, Option<S>)>,
    oss: List,
    /// name, version, version sub-patterns, their versions
    #[allow(clippy::type_complexity)]
    os_data: Vec<(Option<S>, Option<S>, List, Vec<Option<S>>)>,
    devices: DeviceList,
    hbbtv: DeviceList,
    shelltv: DeviceList,
    notebooks: DeviceList,
    vendors: List,
    vendor_brands: Vec<S>,
    oss_short: Vec<(S, S)>,
    os_families: Vec<(S, Vec<S>)>,
    desktop_families: Vec<S>,
    client_browsers: HashMap<S, S>,
    mobile_browsers: Vec<S>,
}

fn opt(f: S) -> Option<S> {
    (f != "\u{1}").then_some(f)
}

fn find_ua_db_file() -> Option<PathBuf> {
    if let Ok(dir) = std::env::var("PL_DATA_DIR") {
        let p = Path::new(&dir).join("ua_db.txt.gz");
        if p.exists() {
            return Some(p);
        }
    }
    for candidate in [
        "/static/data/ua_db.txt.gz",
        "crates/pl-ingest/data/ua_db.txt.gz",
        concat!(env!("CARGO_MANIFEST_DIR"), "/data/ua_db.txt.gz"),
    ] {
        let p = Path::new(candidate);
        if p.exists() {
            return Some(p.to_path_buf());
        }
    }
    None
}

/// Owns both the parsed `Db` (borrowing slices from `_backing`) and `_backing` itself.
/// Field declaration order guarantees `db` drops BEFORE `_backing` (Rust RFC 1857),
/// allowing full unloading of the Matomo database + Aho-Corasick tables when idle.
struct LoadedDb {
    db: Db,
    _backing: Pin<Box<str>>,
    last_used: Instant,
}

static LOADED_DB: Mutex<Option<LoadedDb>> = Mutex::new(None);

fn load_db_from_disk() -> Option<LoadedDb> {
    use std::io::Read;
    let path = find_ua_db_file()?;
    let file = std::fs::File::open(path).ok()?;
    let mut text = String::with_capacity(1 << 20);
    flate2::read::GzDecoder::new(file)
        .read_to_string(&mut text)
        .ok()?;
    let backing: Pin<Box<str>> = Pin::from(text.into_boxed_str());
    // SAFETY: `backing` is heap-allocated and pinned inside `LoadedDb`, and `db` is declared
    // before `_backing` so all `'static` slices into `backing` are dropped before `_backing`.
    // No slice from `db` ever escapes the `LOADED_DB` mutex guard.
    let text_ref: S = unsafe { std::mem::transmute::<&str, &'static str>(&*backing) };
    let db = parse_db_text(text_ref);
    Some(LoadedDb {
        db,
        _backing: backing,
        last_used: Instant::now(),
    })
}

fn parse_db_text(text: S) -> Db {
    let mut d = Db::default();
    let (mut bots, mut clients, mut oss, mut vendors) = (vec![], vec![], vec![], vec![]);
    let mut os_subs: Vec<(Vec<S>, Vec<Option<S>>)> = vec![];
    type Building = (Vec<S>, Vec<(Option<S>, Option<S>, Vec<S>, Vec<Model>)>);
    let mut lists: [Building; 4] = Default::default();
    let mut last_list = 0;
    for line in text.lines() {
        let f: Vec<S> = line.split('\t').collect();
        match f[0] {
            "B" => bots.push(f[1]),
            "C" => {
                clients.push(f[2]);
                d.client_data.push((f[1], opt(f[3]), opt(f[4])));
            }
            "O" => {
                oss.push(f[1]);
                d.os_data
                    .push((opt(f[2]), opt(f[3]), List::default(), vec![]));
                os_subs.push((vec![], vec![]));
            }
            "V" => {
                let o = os_subs.last_mut().expect("V after O");
                o.0.push(f[1]);
                o.1.push(opt(f[2]));
            }
            "D" | "H" | "T" | "N" => {
                last_list = "DHTN".find(f[0]).unwrap();
                let l = &mut lists[last_list];
                l.0.push(f[2]);
                l.1.push((opt(f[1]), opt(f[3]), vec![], vec![]));
            }
            "M" => {
                let e = lists[last_list].1.last_mut().expect("M after device");
                e.2.push(f[1]);
                e.3.push(Model {
                    brand: opt(f[2]),
                    device: opt(f[3]),
                    model: opt(f[4]),
                });
            }
            "F" => {
                d.vendor_brands.push(f[1]);
                vendors.push(f[2]);
            }
            "S" => d.oss_short.push((f[1], f[2])),
            "Y" => d.os_families.push((f[1], f[2..].to_vec())),
            "K" => d.desktop_families.push(f[1]),
            "W" => {
                d.client_browsers.entry(f[2]).or_insert(f[1]);
            }
            "Q" => d.mobile_browsers.push(f[1]),
            _ => {}
        }
    }
    for (o, (pats, versions)) in d.os_data.iter_mut().zip(os_subs) {
        o.2 = List::new(pats);
        o.3 = versions;
    }
    let [dl, hl, tl, nl] = lists.map(|(pats, entries)| DeviceList {
        list: List::new(pats),
        entries: entries
            .into_iter()
            .map(|(brand, device, mp, md)| Device {
                brand,
                device,
                models: List::new(mp),
                model_data: md,
            })
            .collect(),
    });
    d.devices = dl;
    d.hbbtv = hl;
    d.shelltv = tl;
    d.notebooks = nl;
    d.bots = List::new(bots);
    d.clients = List::new(clients);
    d.oss = List::new(oss);
    d.vendors = List::new(vendors);
    d
}

/// Releases the full Matomo 6.3.2 database + Aho-Corasick + compiled regex caches back to OS.
pub fn maybe_unload(max_idle: Duration) -> bool {
    let mut guard = LOADED_DB.lock().unwrap_or_else(|e| e.into_inner());
    if guard
        .as_ref()
        .is_some_and(|l| l.last_used.elapsed() >= max_idle)
    {
        *guard = None;
        let mut rx = RX_CACHE.lock().unwrap_or_else(|e| e.into_inner());
        rx.clear();
        rx.shrink_to(0);
        true
    } else {
        false
    }
}

// ---------- helpers (Util.*) ----------

/// `Util.maybe_unknown/1`
fn known(s: String) -> Option<String> {
    match s.as_str() {
        "" | "Unknown" => None,
        _ => Some(s),
    }
}

/// `Util.Regex.uncapture/2`
fn uncapture(data: &str, caps: &[String]) -> String {
    let mut out = data.to_string();
    for (i, c) in caps.iter().enumerate() {
        out = out.replace(&format!("${}", i + 1), c);
    }
    out
}

/// `Util.Version.sanitize/1`
fn sanitize(v: &str) -> String {
    if v.is_empty() {
        return String::new();
    }
    let mut s = String::with_capacity(v.len());
    let mut it = v.chars().peekable();
    while let Some(c) = it.next() {
        if c == '$' && it.peek().is_some_and(|d| d.is_ascii_digit()) {
            it.next();
            continue;
        }
        s.push(c);
    }
    if s.ends_with('.') {
        s.pop();
    }
    s.replace('_', ".").trim().to_string()
}

/// Elixir `Integer.parse/1`: leading sign and digits, the rest ignored.
fn int_prefix(s: &str) -> Option<i64> {
    let b = s.as_bytes();
    let mut end = usize::from(matches!(b.first(), Some(b'+' | b'-')));
    let start = end;
    while end < b.len() && b[end].is_ascii_digit() {
        end += 1;
    }
    if end == start {
        return None;
    }
    s[..end].parse().ok()
}

/// `Util.Version.to_semver(version, 4)` split into (major, minor, patch, pre).
fn semver4(v: &str) -> (i64, i64, i64, Option<String>) {
    let parts: Vec<&str> = v.splitn(4, '.').collect();
    let get = |i: usize| parts.get(i).copied();
    let (maj, min, patch) = (
        get(0).unwrap_or(""),
        get(1).unwrap_or("0"),
        get(2).unwrap_or("0"),
    );
    let nums = match (int_prefix(maj), int_prefix(min), int_prefix(patch)) {
        (None, _, _) => (0, 0, 0),
        (Some(a), _, _) if a < 0 => (0, 0, 0),
        (Some(a), None, _) => (a, 0, 0),
        (Some(a), Some(b), _) if b < 0 => (a, 0, 0),
        (Some(a), Some(b), None) => (a, b, 0),
        (Some(a), Some(b), Some(c)) if c < 0 => (a, b, 0),
        (Some(a), Some(b), Some(c)) => (a, b, c),
    };
    let sanitize_pre = |p: &str| {
        p.split('.')
            .map(|x| match x.parse::<i64>() {
                Ok(n) if !x.starts_with('+') => n.to_string(),
                _ => x.to_string(),
            })
            .collect::<Vec<_>>()
            .join(".")
    };
    let pre = if parts.len() >= 3 {
        let from_patch = patch.split_once('-').map(|(_, p)| sanitize_pre(p));
        match (from_patch, get(3)) {
            (p, None) => p,
            (Some(p), Some(d)) => Some(format!("{p}.{}", sanitize_pre(d))),
            (None, Some(d)) => Some(sanitize_pre(d)),
        }
    } else {
        None
    };
    (nums.0, nums.1, nums.2, pre)
}

/// `Util.Version.compare/2` (Elixir `Version.compare` over `to_semver_with_pre`).
fn version_cmp(a: &str, b: &str) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    let (a, b) = (semver4(a), semver4(b));
    let pre = |p: Option<String>| p.unwrap_or_else(|| "0".into());
    match (a.0, a.1, a.2).cmp(&(b.0, b.1, b.2)) {
        Ordering::Equal => {}
        o => return o,
    }
    let (pa, pb) = (pre(a.3), pre(b.3));
    let (xa, xb): (Vec<&str>, Vec<&str>) = (pa.split('.').collect(), pb.split('.').collect());
    for (x, y) in xa.iter().zip(&xb) {
        let o = match (x.parse::<u64>(), y.parse::<u64>()) {
            (Ok(m), Ok(n)) => m.cmp(&n),
            (Ok(_), Err(_)) => Ordering::Less,
            (Err(_), Ok(_)) => Ordering::Greater,
            _ => x.cmp(y),
        };
        if o != Ordering::Equal {
            return o;
        }
    }
    xa.len().cmp(&xb.len())
}

impl Db {
    fn os_short<'a>(&'a self, long: &'a str) -> &'a str {
        self.oss_short
            .iter()
            .find(|(_, l)| *l == long)
            .map(|(s, _)| *s)
            .unwrap_or(long)
    }

    /// `Util.OS.family/1` of an OS name.
    fn os_family(&self, name: &str) -> Option<S> {
        let short = self.os_short(name);
        self.os_families
            .iter()
            .find(|(_, codes)| codes.iter().any(|c| *c == short))
            .map(|(f, _)| *f)
    }

    /// `Util.OS.desktop_only?/1`
    fn desktop_only(&self, name: &str) -> bool {
        self.os_family(name)
            .is_some_and(|f| self.desktop_families.contains(&f))
    }

    /// `Util.Client.mobile_only?/1`
    fn mobile_only(&self, client: Option<&Client>) -> bool {
        let Some(name) = client.and_then(|c| c.name.as_deref()) else {
            return false;
        };
        let short = self.client_browsers.get(name).copied().unwrap_or(name);
        self.mobile_browsers.iter().any(|m| *m == short)
    }

    /// `Util.OS.proper_case/1`
    fn proper_case(&self, os: String) -> String {
        let lower = os.to_lowercase();
        self.oss_short
            .iter()
            .find(|(_, l)| l.to_lowercase() == lower)
            .map(|(_, l)| l.to_string())
            .unwrap_or(os)
    }
}

// ---------- parsers ----------

struct Client {
    kind: String,
    name: Option<String>,
    version: Option<String>,
}

struct Os {
    name: Option<String>,
    version: Option<String>,
}

#[derive(Default)]
struct Dev {
    brand: Option<String>,
    kind: Option<String>,
    model: Option<String>,
}

fn parse_client(d: &Db, ua: &str) -> Option<Client> {
    let (i, caps) = d.clients.first(ua)?;
    let (kind, name, version) = &d.client_data[i];
    Some(Client {
        kind: kind.to_string(),
        name: name
            .as_deref()
            .and_then(|n| known(uncapture(n, &caps).trim().to_string())),
        version: version
            .as_deref()
            .and_then(|v| known(sanitize(&uncapture(v, &caps)))),
    })
}

fn parse_os(d: &Db, ua: &str) -> Option<Os> {
    let (i, caps) = d.oss.first(ua)?;
    let (name, version, subs, sub_versions) = &d.os_data[i];
    let name = name
        .as_deref()
        .and_then(|n| known(d.proper_case(uncapture(n, &caps).trim().to_string())));
    let version = match subs.first(ua) {
        Some((j, sc)) => sub_versions[j]
            .as_deref()
            .map(|v| uncapture(v, &sc))
            .unwrap_or_else(|| uncapture("", &sc)),
        None => version
            .as_deref()
            .map(|v| uncapture(v, &caps))
            .unwrap_or_default(),
    };
    let version = known(sanitize(&version));
    // `maybe_unknown_os/1` (the platform, which only keeps an empty result alive, is not stored)
    if name.is_none() && version.is_none() {
        return None;
    }
    Some(Os { name, version })
}

fn parse_device_list(list: &DeviceList, ua: &str) -> Option<Dev> {
    let (i, _) = list.list.first(ua)?;
    let e = &list.entries[i];
    let m = e.models.first(ua).map(|(j, caps)| (&e.model_data[j], caps));
    let Some((m, caps)) = m else {
        return Some(Dev {
            brand: e.brand.map(String::from).and_then(known),
            kind: e.device.map(String::from).and_then(known),
            model: None,
        });
    };
    let model = match m.model.as_deref().map(|t| uncapture(t, &caps)) {
        None => None,
        Some(s) if s.is_empty() || s == "Build" => None,
        Some(s) => {
            let mut t = sanitize_model(&s);
            if t.ends_with(" TD") {
                t.truncate(t.len() - 3);
            }
            known(t.trim().to_string())
        }
    };
    Some(Dev {
        brand: m.brand.or(e.brand).map(String::from).and_then(known),
        kind: m.device.or(e.device).map(String::from).and_then(known),
        model,
    })
}

fn sanitize_model(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut it = s.chars().peekable();
    while let Some(c) = it.next() {
        if c == '$' && it.peek().is_some_and(|d| d.is_ascii_digit()) {
            it.next();
            continue;
        }
        out.push(if c == '_' { ' ' } else { c });
    }
    out
}

struct Statics {
    hbbtv: Rx,
    shelltv: Rx,
    notebook: Rx,
    desktop_fragment: Rx,
    has_touch: Rx,
    android_tv: Rx,
    android_vr: Rx,
    chrome: Rx,
    chrome_smartphone: Rx,
    generic_tv: Rx,
    misc_tv: Rx,
    opera_tv_store: Rx,
    tablet: Rx,
    android_mobile: Rx,
    android_tablet: Rx,
    opera_tablet: Rx,
}

fn statics() -> &'static Statics {
    static S: OnceLock<Statics> = OnceLock::new();
    let built = |p: &str| Rx::new(&wrap(p)).expect("static regex");
    S.get_or_init(|| Statics {
        hbbtv: built(r"HbbTV/([1-9]{1}(?:\.[0-9]{1}){1,2})"),
        shelltv: built(r"[a-z]+[ _]Shell[ _]\w{6}|tclwebkit(\d+[\.\d]*)"),
        notebook: built("FBMD/"),
        desktop_fragment: built(r"Desktop(?: (x(?:32|64)|WOW64))?;"),
        has_touch: base("Touch"),
        android_tv: base(r"Andr0id|(?:Android(?: UHD)?|Google) TV|\(lite\) TV|BRAVIA"),
        android_vr: base(r"Android( [\.0-9]+)?; Mobile VR;| VR"),
        chrome: base(r"Chrome/[\.0-9]*"),
        chrome_smartphone: base("(?:Mobile|eliboM)"),
        generic_tv: base(r"\(TV;"),
        misc_tv: base(r"SmartTV|Tizen.+ TV .+$"),
        opera_tv_store: base("Opera TV Store| OMI/"),
        tablet: base("Pad/APad"),
        android_mobile: base(r"Android( [\.0-9]+)?; Mobile;|.*\-mobile$"),
        android_tablet: base(r"Android( [\.0-9]+)?; Tablet;|Tablet(?! PC)|.*\-tablet$"),
        opera_tablet: base("Opera Tablet"),
    })
}

fn m(r: &Rx, ua: &str) -> bool {
    r.is_match(ua)
}

/// `Parser.Device.parse/2` without client hints.
fn parse_device(d: &Db, s: &Statics, ua: &str) -> Dev {
    let mut dev = if m(&s.hbbtv, ua) {
        parse_device_list(&d.hbbtv, ua).unwrap_or(Dev {
            kind: Some("tv".into()),
            ..Default::default()
        })
    } else if m(&s.shelltv, ua) {
        parse_device_list(&d.shelltv, ua).unwrap_or(Dev {
            kind: Some("tv".into()),
            ..Default::default()
        })
    } else if m(&s.notebook, ua) {
        parse_device_list(&d.notebooks, ua)
            .or_else(|| parse_device_list(&d.devices, ua))
            .unwrap_or_default()
    } else {
        parse_device_list(&d.devices, ua).unwrap_or_default()
    };
    if dev.brand.is_none() {
        dev.brand = d
            .vendors
            .first(ua)
            .map(|(i, _)| d.vendor_brands[i].to_string());
    }
    dev
}

const APPLE_OS: [&str; 5] = ["iOS", "iPadOS", "Mac", "tvOS", "watchOS"];
const TV_BROWSERS: [&str; 13] = [
    "Crow Browser",
    "Espial TV Browser",
    "Kylo",
    "LUJO TV Browser",
    "LogicUI TV Browser",
    "Open TV Browser",
    "Opera Devices",
    "QJY TV Browser",
    "Quick Search TV",
    "Seraphic Sraf",
    "TiviMate",
    "TV Bro",
    "Vewd Browser",
];

/// `UAInspector.Parser.parse_client/2`: the device type after all of its fix-ups.
fn device_type(
    d: &Db,
    s: &Statics,
    ua: &str,
    client: Option<&Client>,
    os: Option<&Os>,
) -> Option<String> {
    let mut dev = parse_device(d, s, ua);
    let os_name = os.and_then(|o| o.name.as_deref());
    let os_version = os.and_then(|o| o.version.as_deref());
    let os_family = os_name.and_then(|n| d.os_family(n));
    let set = |dev: &mut Dev, t: &str| dev.kind = Some(t.to_string());
    if m(&s.opera_tv_store, ua) {
        set(&mut dev, "tv");
    }
    if m(&s.android_tv, ua) {
        set(&mut dev, "tv");
    }
    if dev.kind.is_none()
        && client
            .and_then(|c| c.name.as_deref())
            .is_some_and(|n| TV_BROWSERS.contains(&n))
    {
        set(&mut dev, "tv");
    }
    // maybe_undetect_apple
    if dev.brand.as_deref() == Some("Apple") && os_name.is_some_and(|n| !APPLE_OS.contains(&n)) {
        dev = Dev::default();
    }
    // maybe_fix_apple
    if dev.brand.is_none() && os_name.is_some_and(|n| APPLE_OS.contains(&n)) {
        dev.brand = Some("Apple".into());
    }
    if dev.kind.is_none() && m(&s.android_vr, ua) {
        set(&mut dev, "wearable");
    }
    // maybe_fix_android_chrome
    if dev.kind.is_none() && os_name == Some("Android") && m(&s.chrome, ua) {
        let t = if m(&s.chrome_smartphone, ua) {
            "smartphone"
        } else {
            "tablet"
        };
        set(&mut dev, t);
    }
    if dev.kind.as_deref() == Some("smartphone") && m(&s.tablet, ua) {
        set(&mut dev, "tablet");
    }
    // maybe_fix_device_type
    if dev.kind.is_none() {
        if m(&s.android_mobile, ua) {
            set(&mut dev, "smartphone");
        } else if m(&s.android_tablet, ua) || m(&s.opera_tablet, ua) {
            set(&mut dev, "tablet");
        }
    }
    // maybe_fix_android
    if let (Some(_), Some(v)) = (os, os_version) {
        if dev.kind.as_deref() == Some("feature phone") && os_family == Some("Android") {
            set(&mut dev, "smartphone");
        } else if dev.kind.is_none() && os_name == Some("Android") {
            use std::cmp::Ordering::Less;
            if version_cmp(v, "2.0.0") == Less {
                set(&mut dev, "smartphone");
            } else if version_cmp(v, "3.0.0") != Less && version_cmp(v, "4.0.0") == Less {
                set(&mut dev, "tablet");
            }
        }
    }
    if dev.kind.is_none() && os_name == Some("Java ME") {
        set(&mut dev, "feature phone");
    }
    // maybe_fix_windows
    if dev.kind.is_none() {
        if os_name == Some("Windows RT") {
            set(&mut dev, "tablet");
        } else if os_name == Some("Windows")
            && os_version.is_some_and(|v| version_cmp(v, "8.0.0") != std::cmp::Ordering::Less)
            && m(&s.has_touch, ua)
        {
            set(&mut dev, "tablet");
        }
    }
    // maybe_fix_misc_tv
    if dev.kind.is_none() && (m(&s.misc_tv, ua) || m(&s.generic_tv, ua)) {
        set(&mut dev, "tv");
    }
    // maybe_detect_desktop
    if dev.kind.is_none()
        && os.is_some()
        && os_name.is_some_and(|n| d.desktop_only(n))
        && !d.mobile_only(client)
    {
        set(&mut dev, "desktop");
    }
    // maybe_fix_desktop
    if dev.kind.as_deref() != Some("desktop") && m(&s.desktop_fragment, ua) {
        set(&mut dev, "desktop");
    }
    let _ = &dev.model;
    dev.kind
}

fn major_minor(v: Option<&str>) -> String {
    match v {
        None => String::new(),
        Some(v) => v.split('.').take(2).collect::<Vec<_>>().join("."),
    }
}

/// `put_user_agent/2`: bots (and Headless Chrome) are flagged; the rest mapped as CE stores it.
pub(crate) fn parse_uncached(ua: &str) -> Ua {
    let mut guard = LOADED_DB.lock().unwrap_or_else(|e| e.into_inner());
    if guard.is_none() {
        *guard = load_db_from_disk();
    }
    let Some(loaded) = guard.as_mut() else {
        return Ua::default();
    };
    loaded.last_used = Instant::now();
    parse_with_db(&loaded.db, ua)
}

fn parse_with_db(d: &Db, ua: &str) -> Ua {
    if d.bots.is_match(ua) {
        return Ua {
            is_bot: true,
            ..Default::default()
        };
    }
    let s = statics();
    let client = parse_client(d, ua);
    let os = parse_os(d, ua);
    let kind = device_type(d, s, ua, client.as_ref(), os.as_ref());
    let name = client.as_ref().and_then(|c| c.name.as_deref());
    if name == Some("Headless Chrome") {
        return Ua {
            is_bot: true,
            ..Default::default()
        };
    }
    let browser = match (&client, name) {
        (None, _) => "",
        (Some(_), Some("Mobile Safari")) => "Safari",
        (Some(_), Some("Chrome Mobile" | "Chrome Mobile iOS")) => "Chrome",
        (Some(_), Some("Firefox Mobile" | "Firefox Mobile iOS")) => "Firefox",
        (Some(_), Some("Opera Mobile" | "Opera Mini" | "Opera Mini iOS")) => "Opera",
        (Some(_), Some("Yandex Browser Lite")) => "Yandex Browser",
        (Some(_), Some("Chrome Webview")) => "Mobile App",
        (Some(c), _) if c.kind == "mobile app" => "Mobile App",
        (Some(_), n) => n.unwrap_or(""),
    };
    let browser_version = match &client {
        Some(c) if c.kind != "mobile app" => major_minor(c.version.as_deref()),
        _ => String::new(),
    };
    let screen_size = match kind.as_deref() {
        Some(
            "smartphone"
            | "feature phone"
            | "portable media player"
            | "phablet"
            | "wearable"
            | "camera",
        ) => "Mobile",
        Some("car browser" | "tablet") => "Tablet",
        Some("tv" | "console" | "desktop") => "Desktop",
        _ => "",
    };
    Ua {
        is_bot: false,
        browser: browser.to_string(),
        browser_version,
        os: os.as_ref().and_then(|o| o.name.clone()).unwrap_or_default(),
        os_version: major_minor(os.as_ref().and_then(|o| o.version.as_deref())),
        screen_size: screen_size.to_string(),
    }
}

/// Hot-path 3-tier UA parser:
/// 1) 16 KB compact cache (~15 ns, 0 allocs)
/// 2) Tier-0 byte-scanner fast path (~150 ns, 0 allocs, never loads Matomo DB)
/// 3) Tier-2 lazy Matomo 6.3.2 fallback (auto-unloaded after idle!)
pub fn parse_compact(ua: &str) -> CompactUa {
    if ua.is_empty() {
        return CompactUa::default();
    }
    if let Some(hit) = UA_CACHE.lock().unwrap().get(ua) {
        return hit;
    }
    if let Some(fast) = try_parse_fast(ua) {
        UA_CACHE.lock().unwrap().put(ua, fast);
        return fast;
    }
    let u = parse_uncached(ua);
    let intern = Interner::global();
    let compact = if u.is_bot {
        CompactUa::bot()
    } else {
        CompactUa {
            browser: intern.intern(&u.browser),
            browser_version: intern.intern(&u.browser_version),
            os: intern.intern(&u.os),
            os_version: intern.intern(&u.os_version),
            screen_size: screen_size_code(&u.screen_size),
            is_bot: false,
        }
    };
    UA_CACHE.lock().unwrap().put(ua, compact);
    compact
}

pub fn parse(ua: &str) -> Ua {
    let c = parse_compact(ua);
    if c.is_bot {
        return Ua {
            is_bot: true,
            ..Default::default()
        };
    }
    let intern = Interner::global();
    Ua {
        is_bot: false,
        browser: intern.resolve_owned(c.browser),
        browser_version: intern.resolve_owned(c.browser_version),
        os: intern.resolve_owned(c.os),
        os_version: intern.resolve_owned(c.os_version),
        screen_size: screen_size_str(c.screen_size).to_string(),
    }
}

/// No-op at startup: keeping the Matomo DB lazy & unloadable saves ~10 MB of idle RSS.
pub fn warm_up() {}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(ua: &str) -> (bool, String, String, String, String, String) {
        let u = parse_uncached(ua);
        (
            u.is_bot,
            u.browser,
            u.browser_version,
            u.os,
            u.os_version,
            u.screen_size,
        )
    }

    #[test]
    fn versions() {
        use std::cmp::Ordering::*;
        assert_eq!(version_cmp("1.0.0", "1.0.1"), Less);
        assert_eq!(version_cmp("1.0.0", "1.0.0.4"), Less);
        assert_eq!(version_cmp("1.2.3", "1.02.03"), Equal);
        assert_eq!(version_cmp("10", "8.0.0"), Greater);
        assert_eq!(version_cmp("3.2", "3.0.0"), Greater);
        assert_eq!(sanitize("10_15_7"), "10.15.7");
        assert_eq!(sanitize("4.$2"), "4");
    }

    #[test]
    fn common_agents() {
        let s = |v: &str| v.to_string();
        assert_eq!(
            p("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.6099.71 Safari/537.36"),
            (false, s("Chrome"), s("120.0"), s("Mac"), s("10.15"), s("Desktop"))
        );
        assert_eq!(
            p("Mozilla/5.0 (iPhone; CPU iPhone OS 17_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.1 Mobile/15E148 Safari/604.1"),
            (false, s("Safari"), s("17.1"), s("iOS"), s("17.1"), s("Mobile"))
        );
        assert_eq!(
            p("Mozilla/5.0 (iPad; CPU OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1"),
            (false, s("Safari"), s("16.6"), s("iPadOS"), s("16.6"), s("Tablet"))
        );
        assert_eq!(
            p("Mozilla/5.0 (Linux; Android 13; SM-S918B) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/119.0.0.0 Mobile Safari/537.36"),
            (false, s("Chrome"), s("119.0"), s("Android"), s("13"), s("Mobile"))
        );
        assert_eq!(
            p("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36 Edg/120.0.0.0"),
            (false, s("Microsoft Edge"), s("120.0"), s("Windows"), s("10"), s("Desktop"))
        );
        assert_eq!(
            p("Mozilla/5.0 (X11; Linux x86_64; rv:121.0) Gecko/20100101 Firefox/121.0"),
            (
                false,
                s("Firefox"),
                s("121.0"),
                s("GNU/Linux"),
                s(""),
                s("Desktop")
            )
        );
        assert!(p("Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)").0);
        assert!(p("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) HeadlessChrome/120.0.0.0 Safari/537.36").0);
    }

    /// Differential check against Matomo's fixtures, converted by hand to Plausible's fields:
    /// `UA_FIXTURES=/path/fixtures.json cargo test --release -p pl-ingest ua_fixtures -- --ignored --nocapture`
    #[test]
    #[ignore]
    fn ua_fixtures() {
        let path = std::env::var("UA_FIXTURES").expect("UA_FIXTURES");
        let rows: Vec<(
            String,
            (bool, String, String, String, String, String),
            String,
        )> = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        let rss = || {
            std::fs::read_to_string("/proc/self/status")
                .unwrap()
                .lines()
                .filter(|l| l.starts_with("VmRSS") || l.starts_with("VmHWM"))
                .collect::<Vec<_>>()
                .join(" ")
        };
        println!("before load: {}", rss());
        let t = std::time::Instant::now();
        warm_up();
        println!("load {:?}: {}", t.elapsed(), rss());
        let t = std::time::Instant::now();
        let mut bad: HashMap<&str, usize> = HashMap::new();
        let mut shown = 0;
        let limit: usize = std::env::var("UA_LIMIT")
            .ok()
            .and_then(|v| v.parse().ok())
            .unwrap_or(usize::MAX);
        for (n, (ua, want, file)) in rows.iter().take(limit).enumerate() {
            if n % 5000 == 0 {
                println!("{n} {:?} {}", t.elapsed(), rss());
            }
            let got = p(ua);
            let fields = [
                "bot",
                "browser",
                "browser_version",
                "os",
                "os_version",
                "screen",
            ];
            let diffs: Vec<&str> = [
                got.0 != want.0,
                got.1 != want.1,
                got.2 != want.2,
                got.3 != want.3,
                got.4 != want.4,
                got.5 != want.5,
            ]
            .iter()
            .zip(fields)
            .filter(|(d, _)| **d)
            .map(|(_, f)| f)
            .collect();
            for f in &diffs {
                *bad.entry(f).or_default() += 1;
            }
            if !diffs.is_empty() && shown < 40 {
                shown += 1;
                println!("{file} {ua}\n  got  {got:?}\n  want {want:?}");
            }
        }
        println!("{} agents in {:?}: {}", rows.len(), t.elapsed(), rss());
        println!("mismatches by field: {bad:?}");
    }

    #[test]
    #[ignore]
    fn ua_mem() {
        let loaded = load_db_from_disk().unwrap();
        let d = &loaded.db;
        for (n, l) in [
            ("bots", &d.bots),
            ("clients", &d.clients),
            ("oss", &d.oss),
            ("vendors", &d.vendors),
            ("devices", &d.devices.list),
            ("hbbtv", &d.hbbtv.list),
            ("shelltv", &d.shelltv.list),
            ("notebooks", &d.notebooks.list),
        ] {
            let _ = l.index();
            let ac = l.index().ac.as_ref().map(|a| a.memory_usage()).unwrap_or(0);
            println!("{n} ac={}KB", ac / 1024);
        }
    }

    #[test]
    #[ignore]
    fn lit_debug() {
        use regex_syntax::hir::literal::{ExtractKind, Extractor};
        for p in [
            "Exabot|ExaleadCloudview",
            "ASK[ _]",
            "AM(350|355)(?:[);/ ]|$)",
        ] {
            let hir = regex_syntax::ParserBuilder::new()
                .unicode(false)
                .utf8(false)
                .build()
                .parse(p);
            println!("{p} parse ok={}", hir.is_ok());
            let hir = hir.unwrap();
            for kind in [ExtractKind::Prefix, ExtractKind::Suffix] {
                let mut ex = Extractor::new();
                ex.kind(kind).limit_class(4).limit_total(64);
                let seq = ex.extract(&hir);
                println!("  {seq:?}");
            }
            println!(
                "  req {:?}",
                required_literals(p).map(|v| v
                    .iter()
                    .map(|l| String::from_utf8_lossy(l).to_string())
                    .collect::<Vec<_>>())
            );
        }
    }

    #[test]
    #[ignore]
    fn ua_index_stats() {
        let loaded = load_db_from_disk().unwrap();
        let d = &loaded.db;
        for (n, l) in [
            ("bots", &d.bots),
            ("clients", &d.clients),
            ("oss", &d.oss),
            ("vendors", &d.vendors),
            ("devices", &d.devices.list),
            ("hbbtv", &d.hbbtv.list),
        ] {
            let ix = l.index();
            println!(
                "{n}: {} pats, {} always, {} literals",
                l.pats.len(),
                ix.always.len(),
                ix.owners.len()
            );
            for &a in ix.always.iter().take(8) {
                println!("   always: {}", l.pats[a as usize]);
            }
        }
        let ua = "Mozilla/5.0 (Linux; Android 13; SM-S918B) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/119.0.0.0 Mobile Safari/537.36";
        let low = ua.to_ascii_lowercase();
        for (n, l) in [
            ("bots", &d.bots),
            ("clients", &d.clients),
            ("oss", &d.oss),
            ("devices", &d.devices.list),
        ] {
            println!("{n} candidates {}", l.candidates(low.as_bytes()).len());
        }
        let t = std::time::Instant::now();
        for _ in 0..20 {
            let _ = parse_uncached(ua);
        }
        println!("per parse {:?}", t.elapsed() / 20);
    }
}
