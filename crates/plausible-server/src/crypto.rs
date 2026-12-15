//! Passwords, TOTP, the TOTP vault and signed tokens, compatible with Plausible CE data:
//! - passwords and recovery codes: bcrypt (CE's bcrypt_elixir, cost 12)
//! - TOTP: NimbleTOTP defaults (SHA-1, 6 digits, 30 s), 20-byte secrets
//! - `users.totp_secret`: Cloak AES.GCM ("AES.GCM.V1" tag, 12-byte IV, AAD "AES256GCM"),
//!   key = TOTP_VAULT_KEY (base64, 32 bytes) or PBKDF2-SHA256(SECRET_KEY_BASE, "totp", 100k)

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use base64::engine::general_purpose::{STANDARD, URL_SAFE_NO_PAD};
use base64::Engine;
use hmac::{Hmac, Mac};
use sha2::Sha256;

pub const BCRYPT_COST: u32 = 12;

pub async fn hash_password(pw: String) -> anyhow::Result<String> {
    Ok(tokio::task::spawn_blocking(move || bcrypt::hash(pw, BCRYPT_COST)).await??)
}

/// Constant-ish time: with no hash we still burn a bcrypt round (CE's `dummy_calculation`).
pub async fn verify_password(pw: String, hash: Option<String>) -> bool {
    tokio::task::spawn_blocking(move || match hash {
        Some(h) => bcrypt::verify(pw, &h).unwrap_or(false),
        None => {
            static DUMMY: std::sync::OnceLock<String> = std::sync::OnceLock::new();
            let h = DUMMY.get_or_init(|| bcrypt::hash("dummy", BCRYPT_COST).unwrap_or_default());
            let _ = bcrypt::verify(pw, h);
            false
        }
    })
    .await
    .unwrap_or(false)
}

pub fn random_bytes<const N: usize>() -> [u8; N] {
    std::array::from_fn(|_| rand::random::<u8>())
}

// ---------- base32 (RFC 4648, no padding), as Elixir's Base.encode32(padding: false) ----------

const B32: &[u8; 32] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";

pub fn base32(data: &[u8]) -> String {
    let mut out = String::new();
    let (mut buf, mut bits) = (0u32, 0u32);
    for &b in data {
        buf = (buf << 8) | b as u32;
        bits += 8;
        while bits >= 5 {
            out.push(B32[((buf >> (bits - 5)) & 31) as usize] as char);
            bits -= 5;
        }
    }
    if bits > 0 {
        out.push(B32[((buf << (5 - bits)) & 31) as usize] as char);
    }
    out
}

// ---------- TOTP ----------

pub fn totp_code(secret: &[u8], step: u64) -> String {
    let mut mac = <Hmac<sha1::Sha1> as Mac>::new_from_slice(secret).expect("hmac key");
    mac.update(&step.to_be_bytes());
    let h = mac.finalize().into_bytes();
    let off = (h[19] & 0xf) as usize;
    let n = u32::from_be_bytes([h[off] & 0x7f, h[off + 1], h[off + 2], h[off + 3]]) % 1_000_000;
    format!("{n:06}")
}

/// CE's `TOTP.valid_code?`: accepts the current and previous 30 s window, never a window at
/// or before `since` (the last used time), so a code works once.
pub fn totp_valid(secret: &[u8], code: &str, now: i64, since: Option<i64>) -> bool {
    let code = code.trim().replace(' ', "");
    if code.len() != 6 {
        return false;
    }
    let since_step = since.map(|s| s.div_euclid(30));
    [now, now - 30].iter().any(|t| {
        let step = t.div_euclid(30);
        since_step.is_none_or(|s| step > s)
            && constant_eq(totp_code(secret, step as u64).as_bytes(), code.as_bytes())
    })
}

pub fn constant_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

pub fn otpauth_uri(email: &str, secret: &[u8]) -> String {
    let enc = |s: &str| {
        url::form_urlencoded::byte_serialize(s.as_bytes())
            .collect::<String>()
            .replace('+', "%20")
    };
    let issuer = crate::PRODUCT_NAME;
    format!(
        "otpauth://totp/{}:{}?secret={}&issuer={}",
        enc(issuer),
        enc(email),
        base32(secret),
        enc(issuer)
    )
}

/// CE recovery code: Base.encode32 of 6 random bytes (10 chars), with O->8 and I->7.
pub fn recovery_code() -> String {
    base32(&random_bytes::<6>())
        .replace('O', "8")
        .replace('I', "7")
}

// ---------- Vault (Cloak AES.GCM) ----------

const VAULT_TAG: &[u8] = b"AES.GCM.V1";
const VAULT_AAD: &[u8] = b"AES256GCM";

#[derive(Clone)]
pub struct Vault {
    keys: Vec<[u8; 32]>,
}

impl Vault {
    pub fn from_env(secret_key_base: &str) -> anyhow::Result<Self> {
        let decode = |k: &str| -> anyhow::Result<Option<[u8; 32]>> {
            match std::env::var(k).ok().filter(|v| !v.trim().is_empty()) {
                None => Ok(None),
                Some(v) => {
                    let b = STANDARD.decode(v.trim()).map_err(|_| {
                        anyhow::anyhow!(
                            "{k} must be Base64 encoded 32 bytes, e.g. `openssl rand -base64 32`"
                        )
                    })?;
                    let arr: [u8; 32] = b
                        .try_into()
                        .map_err(|_| anyhow::anyhow!("{k} must be Base64 encoded 32 bytes"))?;
                    Ok(Some(arr))
                }
            }
        };
        let primary = match decode("TOTP_VAULT_KEY")? {
            Some(k) => k,
            None => {
                let mut k = [0u8; 32];
                pbkdf2::pbkdf2_hmac::<Sha256>(secret_key_base.as_bytes(), b"totp", 100_000, &mut k);
                k
            }
        };
        let mut keys = vec![primary];
        if let Some(f) = decode("TOTP_VAULT_KEY_FALLBACK")? {
            keys.push(f);
        }
        Ok(Self { keys })
    }

    pub fn encrypt(&self, plain: &[u8]) -> Vec<u8> {
        let cipher = Aes256Gcm::new_from_slice(&self.keys[0]).expect("key");
        let iv = random_bytes::<12>();
        let ct = cipher
            .encrypt(
                Nonce::from_slice(&iv),
                Payload {
                    msg: plain,
                    aad: VAULT_AAD,
                },
            )
            .expect("encrypt");
        // aes-gcm appends the 16-byte tag; Cloak stores iv <> tag <> ciphertext.
        let (body, tag) = ct.split_at(ct.len() - 16);
        let mut out = vec![1u8, VAULT_TAG.len() as u8];
        out.extend_from_slice(VAULT_TAG);
        out.extend_from_slice(&iv);
        out.extend_from_slice(tag);
        out.extend_from_slice(body);
        out
    }

    pub fn decrypt(&self, data: &[u8]) -> Option<Vec<u8>> {
        let rest = data
            .strip_prefix(&[1u8, VAULT_TAG.len() as u8][..])?
            .strip_prefix(VAULT_TAG)?;
        if rest.len() < 28 {
            return None;
        }
        let (iv, rest) = rest.split_at(12);
        let (tag, body) = rest.split_at(16);
        let mut ct = body.to_vec();
        ct.extend_from_slice(tag);
        self.keys.iter().find_map(|k| {
            Aes256Gcm::new_from_slice(k)
                .ok()?
                .decrypt(
                    Nonce::from_slice(iv),
                    Payload {
                        msg: &ct,
                        aad: VAULT_AAD,
                    },
                )
                .ok()
        })
    }
}

// ---------- signed tokens ----------

/// `base64url(payload).base64url(hmac)`, payload is JSON with an `exp` unix time.
pub fn sign(secret: &str, purpose: &str, payload: &serde_json::Value) -> String {
    let body = URL_SAFE_NO_PAD.encode(payload.to_string());
    let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(secret.as_bytes()).expect("key");
    mac.update(purpose.as_bytes());
    mac.update(b".");
    mac.update(body.as_bytes());
    format!(
        "{body}.{}",
        URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes())
    )
}

pub fn verify(secret: &str, purpose: &str, token: &str, now: i64) -> Option<serde_json::Value> {
    let (body, sig) = token.split_once('.')?;
    let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(secret.as_bytes()).ok()?;
    mac.update(purpose.as_bytes());
    mac.update(b".");
    mac.update(body.as_bytes());
    mac.verify_slice(&URL_SAFE_NO_PAD.decode(sig).ok()?).ok()?;
    let v: serde_json::Value = serde_json::from_slice(&URL_SAFE_NO_PAD.decode(body).ok()?).ok()?;
    if v.get("exp")
        .and_then(|e| e.as_i64())
        .is_some_and(|e| e >= now)
    {
        Some(v)
    } else {
        None
    }
}

pub fn b64url(b: &[u8]) -> String {
    URL_SAFE_NO_PAD.encode(b)
}

pub fn b64url_decode(s: &str) -> Option<Vec<u8>> {
    URL_SAFE_NO_PAD.decode(s).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn totp_rfc6238_sha1() {
        // RFC 6238 test secret "12345678901234567890", T=59 -> 94287082 (8 digits) -> 287082.
        assert_eq!(totp_code(b"12345678901234567890", 59 / 30), "287082");
        assert!(totp_valid(b"12345678901234567890", "287082", 59, None));
        assert!(!totp_valid(b"12345678901234567890", "287082", 59, Some(59)));
    }

    #[test]
    fn base32_matches_elixir() {
        assert_eq!(base32(b"foobar"), "MZXW6YTBOI");
        assert_eq!(recovery_code().len(), 10);
    }

    #[test]
    fn vault_roundtrip_and_layout() {
        let v = Vault {
            keys: vec![[7u8; 32]],
        };
        let enc = v.encrypt(b"secret");
        assert_eq!(&enc[..12], b"\x01\x0aAES.GCM.V1");
        assert_eq!(v.decrypt(&enc).unwrap(), b"secret");
    }

    #[test]
    fn tokens() {
        let t = sign(
            "k",
            "reset",
            &serde_json::json!({"email": "a@b", "exp": 100}),
        );
        assert!(verify("k", "reset", &t, 50).is_some());
        assert!(verify("k", "reset", &t, 101).is_none());
        assert!(verify("k", "other", &t, 50).is_none());
    }
}
