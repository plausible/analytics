//! Port of `Plausible.Ingestion.Geolocation`: country, subdivisions and city from a
//! MaxMind-format database (MaxMind GeoLite2/GeoIP2 or DB-IP), backed by our zero-mmap
//! `pread` reader + fixed 48 KB direct-mapped IP cache!

use std::net::IpAddr;
use std::path::Path;
use std::sync::{Arc, Mutex, RwLock};

use crate::city_overrides;
use crate::intern::{hash64, Interner, Sym};
use crate::mmdb::MmdbReader;

const IP_CACHE_SIZE: usize = 2048; // power of 2; 2048 * 24 bytes = 48 KB total!

#[derive(Debug, Default, Clone, Copy)]
pub struct CompactLocation {
    pub country_code: Sym,
    pub subdivision1_code: Sym,
    pub subdivision2_code: Sym,
    pub city_geoname_id: i32,
}

#[derive(Debug, Default, Clone)]
pub struct Location {
    pub country_code: String,
    pub subdivision1_code: String,
    pub subdivision2_code: String,
    pub city_geoname_id: i32,
    pub region_name: String,
    pub city_name: String,
}

#[derive(Clone, Copy, Default)]
struct CacheEntry {
    tag: u64,
    loc: CompactLocation,
}

struct GeoCache {
    slots: Vec<CacheEntry>,
}

impl GeoCache {
    fn new() -> Self {
        Self { slots: Vec::new() }
    }

    fn get(&self, tag: u64) -> Option<CompactLocation> {
        if self.slots.is_empty() {
            return None;
        }
        let e = self.slots[(tag as usize) & (IP_CACHE_SIZE - 1)];
        (e.tag == tag).then_some(e.loc)
    }

    fn put(&mut self, tag: u64, loc: CompactLocation) {
        if self.slots.is_empty() {
            self.slots = vec![CacheEntry::default(); IP_CACHE_SIZE];
        }
        self.slots[(tag as usize) & (IP_CACHE_SIZE - 1)] = CacheEntry { tag, loc };
    }

    fn clear(&mut self) {
        self.slots.clear();
        self.slots.shrink_to(0);
    }
}

#[derive(Clone, Default)]
pub struct Geo {
    reader: Arc<RwLock<Option<MmdbReader>>>,
    cache: Arc<Mutex<GeoCache>>,
}

impl Default for GeoCache {
    fn default() -> Self {
        Self::new()
    }
}

impl Geo {
    pub fn load(&self, path: &Path) -> std::io::Result<()> {
        let r = MmdbReader::open(path)?;
        *self.reader.write().unwrap() = Some(r);
        self.cache.lock().unwrap().clear();
        Ok(())
    }

    pub fn is_loaded(&self) -> bool {
        self.reader.read().unwrap().is_some()
    }

    /// Hot-path compact lookup returning interned `Sym` handles with zero allocations on cache hit.
    /// Returns `(CompactLocation, Option<(region_code, region_name)>, Option<(city_id, city_name)>)`
    /// only when new names were read from disk (cache miss).
    pub fn lookup_compact(
        &self,
        ip: &str,
    ) -> Option<(
        CompactLocation,
        Option<(String, String)>,
        Option<(i32, String)>,
    )> {
        let addr: IpAddr = ip.parse().ok()?;
        let tag = ip_tag(addr);
        if let Some(cached) = self.cache.lock().unwrap().get(tag) {
            return if cached.country_code.is_empty() {
                None
            } else {
                Some((cached, None, None))
            };
        }

        let guard = self.reader.read().unwrap();
        let reader = guard.as_ref()?;
        let rec = match reader.lookup(addr) {
            Some(r) => r,
            None => {
                drop(guard);
                self.cache
                    .lock()
                    .unwrap()
                    .put(tag, CompactLocation::default());
                return None;
            }
        };
        drop(guard);

        let mut country = if !rec.country_code.is_empty() {
            rec.country_code
        } else {
            rec.registered_country_code
        };
        if country.is_empty() && rec.is_anonymous_vpn {
            country = "A1".to_string();
        }
        if country.is_empty() {
            self.cache
                .lock()
                .unwrap()
                .put(tag, CompactLocation::default());
            return None;
        }

        let interner = Interner::global();
        let (subdiv1_code_str, subdiv2_code_str) = if !rec.subdiv1_code.is_empty() {
            let s1 = format!("{country}-{}", rec.subdiv1_code);
            let s2 = if !rec.subdiv2_code.is_empty() {
                format!("{country}-{}", rec.subdiv2_code)
            } else {
                String::new()
            };
            (s1, s2)
        } else {
            (String::new(), String::new())
        };

        let raw_city = rec.city_geoname_id;
        let city = city_overrides::get(raw_city);

        let compact = CompactLocation {
            country_code: interner.intern(&country),
            subdivision1_code: interner.intern(&subdiv1_code_str),
            subdivision2_code: interner.intern(&subdiv2_code_str),
            city_geoname_id: city,
        };
        self.cache.lock().unwrap().put(tag, compact);

        let new_region = (!subdiv1_code_str.is_empty() && !rec.subdiv1_name.is_empty())
            .then_some((subdiv1_code_str, rec.subdiv1_name));
        let new_city = (city != 0 && city == raw_city && !rec.city_name.is_empty())
            .then_some((city, rec.city_name));
        Some((compact, new_region, new_city))
    }

    /// Full owned lookup (used in unit tests).
    pub fn lookup(&self, ip: &str) -> Option<Location> {
        let addr: IpAddr = ip.parse().ok()?;
        let guard = self.reader.read().unwrap();
        let rec = guard.as_ref()?.lookup(addr)?;
        let mut country = if !rec.country_code.is_empty() {
            rec.country_code
        } else {
            rec.registered_country_code
        };
        if country.is_empty() && rec.is_anonymous_vpn {
            country = "A1".to_string();
        }
        if country.is_empty() {
            return None;
        }
        let s1 = if !rec.subdiv1_code.is_empty() {
            format!("{country}-{}", rec.subdiv1_code)
        } else {
            String::new()
        };
        let s2 = if !rec.subdiv2_code.is_empty() {
            format!("{country}-{}", rec.subdiv2_code)
        } else {
            String::new()
        };
        let raw_city = rec.city_geoname_id;
        let city = city_overrides::get(raw_city);
        Some(Location {
            country_code: country,
            subdivision1_code: s1,
            subdivision2_code: s2,
            city_geoname_id: city,
            region_name: rec.subdiv1_name,
            city_name: if city == raw_city {
                rec.city_name
            } else {
                String::new()
            },
        })
    }
}

#[inline]
fn ip_tag(addr: IpAddr) -> u64 {
    let h = match addr {
        IpAddr::V4(v4) => {
            let mut b = [0u8; 5];
            b[0] = 4;
            b[1..].copy_from_slice(&v4.octets());
            hash64(&b)
        }
        IpAddr::V6(v6) => {
            let mut b = [0u8; 17];
            b[0] = 6;
            b[1..].copy_from_slice(&v6.octets());
            hash64(&b)
        }
    };
    if h == 0 { 1 } else { h }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn upstream_test_database() {
        let geo = Geo::default();
        geo.load(Path::new(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/../../fixtures/GeoLite2-City-Test.mmdb"
        )))
        .unwrap();
        let loc = geo.lookup("2.125.160.216").unwrap();
        assert_eq!(loc.country_code, "GB");
        assert_eq!(loc.subdivision1_code, "GB-ENG");
        assert_eq!(loc.subdivision2_code, "GB-WBK");
        assert_eq!(loc.city_geoname_id, 2655045);
        assert_eq!(loc.region_name, "England");
        assert_eq!(loc.city_name, "Boxford");
        assert!(geo.lookup("127.0.0.1").is_none());
        assert!(geo.lookup("not an ip").is_none());

        // Also test compact lookup + cache hit!
        let (c1, _, _) = geo.lookup_compact("2.125.160.216").unwrap();
        let (c2, reg2, city2) = geo.lookup_compact("2.125.160.216").unwrap();
        assert_eq!(c1.city_geoname_id, 2655045);
        assert_eq!(c2.city_geoname_id, 2655045);
        assert!(reg2.is_none() && city2.is_none());
        assert_eq!(Interner::global().resolve_owned(c2.country_code), "GB");
        assert_eq!(Interner::global().resolve_owned(c2.subdivision1_code), "GB-ENG");
    }
}
