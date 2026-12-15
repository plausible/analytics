//! Port of `PlausibleWeb.RemoteIP.get/1`: header precedence for the client IP.

use std::net::SocketAddr;

use axum::http::HeaderMap;

fn header<'a>(h: &'a HeaderMap, name: &str) -> Option<&'a str> {
    h.get(name)
        .and_then(|v| v.to_str().ok())
        .map(str::trim)
        .filter(|v| !v.is_empty())
}

fn strip_port(ip: &str) -> &str {
    // "1.2.3.4:5678" -> "1.2.3.4"; "[::1]:80" -> "::1"; bare IPv6 untouched.
    if let Some(rest) = ip.strip_prefix('[') {
        return rest.split(']').next().unwrap_or(rest);
    }
    match ip.matches(':').count() {
        1 => ip.split(':').next().unwrap_or(ip),
        _ => ip,
    }
}

pub fn get(h: &HeaderMap, peer: SocketAddr) -> String {
    if let Some(v) = header(h, "x-plausible-ip") {
        return v.to_string();
    }
    if let Some(v) = header(h, "cf-connecting-ip") {
        return v.to_string();
    }
    if let Some(v) = header(h, "x-forwarded-for").or_else(|| header(h, "b-forwarded-for")) {
        if let Some(first) = v.split(',').next() {
            return strip_port(first.trim()).to_string();
        }
    }
    if let Some(v) = header(h, "forwarded") {
        for part in v.split(';').flat_map(|p| p.split(',')) {
            if let Some(ip) = part.trim().strip_prefix("for=") {
                return strip_port(ip.trim_matches('"')).to_string();
            }
        }
    }
    peer.ip().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn precedence() {
        let peer: SocketAddr = "9.9.9.9:1".parse().unwrap();
        let mut h = HeaderMap::new();
        assert_eq!(get(&h, peer), "9.9.9.9");
        h.insert("x-forwarded-for", "1.1.1.1:80, 2.2.2.2".parse().unwrap());
        assert_eq!(get(&h, peer), "1.1.1.1");
        h.insert("cf-connecting-ip", "3.3.3.3".parse().unwrap());
        assert_eq!(get(&h, peer), "3.3.3.3");
    }
}
