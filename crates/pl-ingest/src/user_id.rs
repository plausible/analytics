//! Port of `generate_user_id/4`: SipHash-2-4 over ua + ip + domain + root domain,
//! keyed with the daily salt. Zero heap allocations.

use std::hash::Hasher;

use siphasher::sip::SipHasher24;

#[inline]
fn root_domain(hostname: &str) -> &str {
    if hostname == "(none)" || hostname.parse::<std::net::Ipv4Addr>().is_ok() {
        return hostname;
    }
    psl::domain_str(hostname).unwrap_or(hostname)
}

#[inline]
pub fn generate(salt: &[u8], user_agent: &str, ip: &str, domain: &str, hostname: &str) -> i64 {
    let mut key = [0u8; 16];
    let n = salt.len().min(16);
    key[..n].copy_from_slice(&salt[..n]);
    let mut h = SipHasher24::new_with_key(&key);
    h.write(user_agent.as_bytes());
    h.write(ip.as_bytes());
    h.write(domain.as_bytes());
    h.write(root_domain(hostname).as_bytes());
    h.finish() as i64
}

#[cfg(test)]
mod tests {
    #[test]
    fn root() {
        assert_eq!(super::root_domain("blog.example.co.uk"), "example.co.uk");
        assert_eq!(super::root_domain("10.0.0.1"), "10.0.0.1");
    }
    #[test]
    fn stable() {
        let a = super::generate(&[1; 16], "ua", "1.2.3.4", "e.com", "e.com");
        assert_eq!(
            a,
            super::generate(&[1; 16], "ua", "1.2.3.4", "e.com", "e.com")
        );
        assert_ne!(
            a,
            super::generate(&[2; 16], "ua", "1.2.3.4", "e.com", "e.com")
        );
    }
}
