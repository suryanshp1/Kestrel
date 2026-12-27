use aes_gcm::{
    aead::{Aead, KeyInit, OsRng, Payload},
    Aes256Gcm, Nonce,
};
use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use rand_core::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

const PBKDF2_ROUNDS: u32 = 600_000;
const MIN_V2_ROUNDS: u32 = 100_000;
const MAX_ALLOWED_ROUNDS: u32 = 2_000_000;
const LEGACY_KDF_ROUNDS: u32 = 100_000;
const MAX_CIPHERTEXT_B64_BYTES: usize = 32 * 1024 * 1024;

fn zeroize_bytes(buf: &mut [u8]) {
    for b in buf.iter_mut() {
        unsafe { std::ptr::write_volatile(b, 0) };
    }
    std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
}

fn envelope_aad(version: u32, kdf: &str, rounds: u32, salt_b64: &str) -> Vec<u8> {
    format!("kestrel-vault|v={}|kdf={}|r={}|s={}", version, kdf, rounds, salt_b64).into_bytes()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultEnvelope {
    pub version: u32,
    pub kdf: String,
    pub rounds: u32,
    pub salt_b64: String,
    pub nonce_b64: String,
    pub ciphertext_b64: String,
    pub zero_knowledge: bool,
}

struct HmacSha256State {
    inner_base: Sha256,
    outer_base: Sha256,
}

impl HmacSha256State {
    fn new(key: &[u8]) -> Self {
        const BLOCK_SIZE: usize = 64;
        let mut k_block = [0u8; BLOCK_SIZE];
        if key.len() > BLOCK_SIZE {
            let h = Sha256::digest(key);
            k_block[..32].copy_from_slice(&h);
        } else {
            k_block[..key.len()].copy_from_slice(key);
        }
        let mut ipad = [0x36u8; BLOCK_SIZE];
        let mut opad = [0x5cu8; BLOCK_SIZE];
        for i in 0..BLOCK_SIZE {
            ipad[i] ^= k_block[i];
            opad[i] ^= k_block[i];
        }
        let mut inner_base = Sha256::new();
        inner_base.update(ipad);
        let mut outer_base = Sha256::new();
        outer_base.update(opad);
        zeroize_bytes(&mut k_block);
        zeroize_bytes(&mut ipad);
        zeroize_bytes(&mut opad);
        Self { inner_base, outer_base }
    }

    fn mac(&self, msg: &[u8]) -> [u8; 32] {
        let mut inner = self.inner_base.clone();
        inner.update(msg);
        let inner_hash = inner.finalize();

        let mut outer = self.outer_base.clone();
        outer.update(inner_hash);
        let mut out = [0u8; 32];
        out.copy_from_slice(&outer.finalize());
        out
    }
}

/// RFC 2898 PBKDF2-HMAC-SHA256 producing a 256-bit key (block 1 only).
/// Precomputes ipad/opad SHA-256 mid-states once (~2× faster than recomputing per round).
fn pbkdf2_hmac_sha256(passphrase: &[u8], salt: &[u8], rounds: u32) -> [u8; 32] {
    let hmac = HmacSha256State::new(passphrase);
    let mut salt_block = Vec::with_capacity(salt.len() + 4);
    salt_block.extend_from_slice(salt);
    salt_block.extend_from_slice(&1u32.to_be_bytes());
    let mut u = hmac.mac(&salt_block);
    let mut result = u;
    for _ in 1..rounds.max(1) {
        u = hmac.mac(&u);
        for i in 0..32 {
            result[i] ^= u[i];
        }
    }
    zeroize_bytes(&mut u);
    result
}

/// Legacy v1 KDF retained strictly for backward-compatible decryption of old envelopes.
fn derive_key_legacy_v1(passphrase: &str, salt: &[u8; 16], rounds: u32) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(salt);
    h.update(passphrase.as_bytes());
    let mut digest = h.finalize();
    for i in 1..rounds {
        let mut round = Sha256::new();
        round.update(digest);
        round.update(salt);
        round.update(i.to_le_bytes());
        digest = round.finalize();
    }
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}

/// Encrypts Spaces, bookmarks, and custom filter rules into a zero-knowledge AES-256-GCM envelope
/// using OWASP-recommended PBKDF2-HMAC-SHA256 (600,000 iterations).
pub fn encrypt_vault(plaintext_json: &str, passphrase: &str) -> Result<VaultEnvelope, String> {
    if passphrase.chars().count() < 8 {
        return Err("Vault passphrase must be at least 8 characters".into());
    }
    if passphrase.len() > 1024 {
        return Err("Vault passphrase exceeds maximum length (1024 bytes)".into());
    }
    let mut salt = [0u8; 16];
    let mut nonce_bytes = [0u8; 12];
    OsRng.fill_bytes(&mut salt);
    OsRng.fill_bytes(&mut nonce_bytes);

    let salt_b64 = B64.encode(salt);
    let aad = envelope_aad(2, "pbkdf2-hmac-sha256", PBKDF2_ROUNDS, &salt_b64);
    let mut key = pbkdf2_hmac_sha256(passphrase.as_bytes(), &salt, PBKDF2_ROUNDS);
    let cipher = Aes256Gcm::new_from_slice(&key).map_err(|e| format!("Key error: {}", e));
    zeroize_bytes(&mut key);
    let cipher = cipher?;
    let ct = cipher
        .encrypt(
            Nonce::from_slice(&nonce_bytes),
            Payload { msg: plaintext_json.as_bytes(), aad: &aad },
        )
        .map_err(|_| "Encryption failed".to_string())?;

    Ok(VaultEnvelope {
        version: 2,
        kdf: "pbkdf2-hmac-sha256".into(),
        rounds: PBKDF2_ROUNDS,
        salt_b64,
        nonce_b64: B64.encode(nonce_bytes),
        ciphertext_b64: B64.encode(ct),
        zero_knowledge: true,
    })
}

/// Decrypts a zero-knowledge AES-256-GCM vault envelope (v2 PBKDF2 with AAD or legacy v1) back into JSON.
pub fn decrypt_vault(envelope: &VaultEnvelope, passphrase: &str) -> Result<String, String> {
    if envelope.ciphertext_b64.len() > MAX_CIPHERTEXT_B64_BYTES {
        return Err("Vault ciphertext exceeds maximum allowed size".into());
    }
    let salt_vec = B64.decode(&envelope.salt_b64).map_err(|_| "Invalid salt".to_string())?;
    let nonce_vec = B64.decode(&envelope.nonce_b64).map_err(|_| "Invalid nonce".to_string())?;
    let ct = B64
        .decode(&envelope.ciphertext_b64)
        .map_err(|_| "Invalid ciphertext".to_string())?;
    if salt_vec.len() != 16 || nonce_vec.len() != 12 {
        return Err("Malformed vault envelope parameters".into());
    }
    if envelope.rounds > MAX_ALLOWED_ROUNDS {
        return Err(format!("Vault rounds exceed safe maximum ({})", MAX_ALLOWED_ROUNDS));
    }
    let mut salt = [0u8; 16];
    salt.copy_from_slice(&salt_vec);

    let is_v2 = envelope.kdf == "pbkdf2-hmac-sha256" || envelope.version >= 2;
    let rounds = if is_v2 {
        if envelope.rounds < MIN_V2_ROUNDS {
            return Err(format!("Vault rounds below minimum ({})", MIN_V2_ROUNDS));
        }
        envelope.rounds
    } else {
        envelope.rounds.max(LEGACY_KDF_ROUNDS)
    };

    let mut key = if is_v2 {
        pbkdf2_hmac_sha256(passphrase.as_bytes(), &salt, rounds)
    } else {
        derive_key_legacy_v1(passphrase, &salt, rounds)
    };
    let cipher = Aes256Gcm::new_from_slice(&key).map_err(|e| format!("Key error: {}", e));
    zeroize_bytes(&mut key);
    let cipher = cipher?;
    let aad = envelope_aad(envelope.version, &envelope.kdf, envelope.rounds, &envelope.salt_b64);
    let pt = if is_v2 {
        cipher
            .decrypt(Nonce::from_slice(&nonce_vec), Payload { msg: ct.as_slice(), aad: &aad })
            .map_err(|_| "Decryption failed (wrong passphrase or tampered vault)".to_string())?
    } else {
        cipher
            .decrypt(Nonce::from_slice(&nonce_vec), ct.as_slice())
            .map_err(|_| "Decryption failed (wrong passphrase or tampered vault)".to_string())?
    };
    String::from_utf8(pt).map_err(|_| "Decoded vault is not UTF-8".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pbkdf2_matches_rfc6070_style_vector() {
        // Known PBKDF2-HMAC-SHA256 vector (password="password", salt="salt", c=2)
        let dk = pbkdf2_hmac_sha256(b"password", b"salt", 2);
        assert_eq!(
            hex::encode(dk),
            "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43"
        );
    }

    #[test]
    fn roundtrips_encrypted_vault_and_rejects_wrong_password() {
        let payload = r#"{"spaces":["Personal","Work"],"rules":["||ads.example^"]}"#;
        let env = encrypt_vault(payload, "correct-horse-battery").expect("encrypt");
        assert!(env.zero_knowledge);
        assert_eq!(env.version, 2);
        assert_eq!(env.kdf, "pbkdf2-hmac-sha256");
        assert!(!env.ciphertext_b64.contains("Personal"));

        let dec = decrypt_vault(&env, "correct-horse-battery").expect("decrypt");
        assert_eq!(dec, payload);
        assert!(decrypt_vault(&env, "wrong-password").is_err());
    }

    #[test]
    fn decrypts_legacy_v1_envelope() {
        let mut salt = [7u8; 16];
        let nonce = [3u8; 12];
        salt[0] = 42;
        let key = derive_key_legacy_v1("legacy-passphrase", &salt, LEGACY_KDF_ROUNDS);
        let cipher = Aes256Gcm::new_from_slice(&key).unwrap();
        let ct = cipher.encrypt(Nonce::from_slice(&nonce), b"{\"legacy\":true}".as_ref()).unwrap();
        let env = VaultEnvelope {
            version: 1,
            kdf: "salted-sha256-iter".into(),
            rounds: LEGACY_KDF_ROUNDS,
            salt_b64: B64.encode(salt),
            nonce_b64: B64.encode(nonce),
            ciphertext_b64: B64.encode(ct),
            zero_knowledge: true,
        };
        assert_eq!(decrypt_vault(&env, "legacy-passphrase").unwrap(), "{\"legacy\":true}");
    }

    #[test]
    fn rejects_vault_round_downgrade_and_dos() {
        let mut env = encrypt_vault(r#"{"ok":true}"#, "strong-passphrase").unwrap();
        env.rounds = 10_000;
        assert!(decrypt_vault(&env, "strong-passphrase").is_err());
        env.rounds = u32::MAX;
        assert!(decrypt_vault(&env, "strong-passphrase").is_err());
    }
}
