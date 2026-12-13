use anyhow::{anyhow, ensure, Context, Result};
use argon2::{Algorithm, Argon2, Params, Version};
use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    XChaCha20Poly1305, XNonce,
};
use rand::{rngs::OsRng, RngCore};
use rusqlite::{params, Connection, OptionalExtension};
use std::{
    collections::HashMap,
    fs::{self, File},
    io::Write,
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

const VAULT_FILE_MAGIC: &str = "POTAGSVAULT1";
const WRAP_AAD: &[u8] = b"POTAGS_VAULT_MASTER_KEY_WRAP_V1";
const ARGON2_M_COST: u32 = 19_456;
const ARGON2_T_COST: u32 = 2;
const ARGON2_P_COST: u32 = 1;
const DEFAULT_AUTO_LOCK_SECS: u64 = 600;

#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn potags_biometric_type() -> i32;
    fn potags_biometric_verify(reason_utf8: *const std::ffi::c_char, timeout_sec: u32) -> bool;
}

pub fn biometric_type_name() -> &'static str {
    #[cfg(target_os = "macos")]
    {
        match unsafe { potags_biometric_type() } {
            1 => "touch_id",
            2 => "face_id",
            3 => "optic_id",
            _ => "none",
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        "none"
    }
}

pub fn verify_system_biometric(reason: &str) -> bool {
    #[cfg(target_os = "macos")]
    {
        std::ffi::CString::new(reason)
            .is_ok_and(|c| unsafe { potags_biometric_verify(c.as_ptr(), 30) })
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = reason;
        false
    }
}

struct UnlockedVault {
    master_key: [u8; 32],
    last_used: Instant,
    ttl: Duration,
    preview_dir: Option<PathBuf>,
}

impl Drop for UnlockedVault {
    fn drop(&mut self) {
        self.master_key.fill(0);
        if let Some(ref dir) = self.preview_dir {
            let _ = fs::remove_dir_all(dir);
        }
    }
}

static SESSIONS: OnceLock<Mutex<HashMap<String, UnlockedVault>>> = OnceLock::new();

fn sessions() -> &'static Mutex<HashMap<String, UnlockedVault>> {
    SESSIONS.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn session_key(db_path: &Path, library_id: &str) -> String {
    format!("{}::{library_id}", db_path.display())
}

pub fn is_unlocked(sess_key: &str) -> bool {
    let mut map = sessions().lock().unwrap();
    if let Some(entry) = map.get(sess_key) {
        if entry.last_used.elapsed() <= entry.ttl {
            return true;
        }
    }
    map.remove(sess_key);
    false
}

pub fn active_master_key(sess_key: &str) -> Result<[u8; 32]> {
    let mut map = sessions().lock().unwrap();
    if let Some(entry) = map.get_mut(sess_key) {
        if entry.last_used.elapsed() <= entry.ttl {
            entry.last_used = Instant::now();
            return Ok(entry.master_key);
        }
    }
    map.remove(sess_key);
    Err(anyhow!("VAULT_LOCKED"))
}

pub fn cache_unlocked_key(sess_key: &str, key: [u8; 32], ttl_secs: u64, preview_dir: PathBuf) {
    let mut map = sessions().lock().unwrap();
    map.insert(
        sess_key.to_string(),
        UnlockedVault {
            master_key: key,
            last_used: Instant::now(),
            ttl: Duration::from_secs(ttl_secs.clamp(30, 86_400)),
            preview_dir: Some(preview_dir),
        },
    );
}

pub fn lock_session(sess_key: &str) -> bool {
    sessions().lock().unwrap().remove(sess_key).is_some()
}

pub fn derive_kek(secret: &str, salt: &[u8], m_cost: u32, t_cost: u32, p_cost: u32) -> Result<[u8; 32]> {
    let params = Params::new(m_cost, t_cost, p_cost, Some(32))
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let argon2 = Argon2::new(Algorithm::Argon2id, Version::V0x13, params);
    let mut kek = [0u8; 32];
    argon2
        .hash_password_into(secret.as_bytes(), salt, &mut kek)
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    Ok(kek)
}

pub fn wrap_master_key(master_key: &[u8; 32], secret: &str) -> Result<(String, Vec<u8>)> {
    let mut salt_raw = [0u8; 16];
    let mut nonce = [0u8; 24];
    OsRng.fill_bytes(&mut salt_raw);
    OsRng.fill_bytes(&mut nonce);
    let salt_hex = hex::encode(salt_raw);
    let kek = derive_kek(secret, salt_hex.as_bytes(), ARGON2_M_COST, ARGON2_T_COST, ARGON2_P_COST)?;
    let cipher = XChaCha20Poly1305::new_from_slice(&kek).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let ct = cipher
        .encrypt(XNonce::from_slice(&nonce), Payload { msg: master_key, aad: WRAP_AAD })
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let mut blob = Vec::with_capacity(24 + ct.len());
    blob.extend_from_slice(&nonce);
    blob.extend_from_slice(&ct);
    Ok((salt_hex, blob))
}

pub fn unwrap_master_key(
    blob: &[u8],
    secret: &str,
    salt_hex: &str,
    m_cost: u32,
    t_cost: u32,
    p_cost: u32,
) -> Result<[u8; 32]> {
    if blob.len() < 24 + 32 + 16 {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let kek = derive_kek(secret, salt_hex.as_bytes(), m_cost, t_cost, p_cost)?;
    let cipher = XChaCha20Poly1305::new_from_slice(&kek).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let plain = cipher
        .decrypt(XNonce::from_slice(&blob[..24]), Payload { msg: &blob[24..], aad: WRAP_AAD })
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let key: [u8; 32] = plain.try_into().map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    Ok(key)
}

pub fn setup_vault_config(
    conn: &Connection,
    library_id: &str,
    passphrase: &str,
    enable_touch_id: bool,
    biometric_secret: Option<&str>,
    auto_lock_secs: Option<u64>,
    now: &str,
) -> Result<[u8; 32]> {
    ensure!(passphrase.len() >= 4, "INVALID_PARAMS");
    let exists: Option<i64> = conn
        .query_row("SELECT 1 FROM analysis_vault_config WHERE library_id = ?1", [library_id], |r| r.get(0))
        .optional()?;
    ensure!(exists.is_none(), "MERGE_CONFLICT");

    let mut master_key = [0u8; 32];
    OsRng.fill_bytes(&mut master_key);
    let (salt_hex, wrapped_pass) = wrap_master_key(&master_key, passphrase)?;
    let (bio_salt, wrapped_bio) = match biometric_secret.filter(|s| !s.is_empty()) {
        Some(sec) if enable_touch_id => {
            let (s, b) = wrap_master_key(&master_key, sec)?;
            (Some(s), Some(b))
        }
        _ => (None, None),
    };
    let ttl = auto_lock_secs.unwrap_or(DEFAULT_AUTO_LOCK_SECS).clamp(30, 86_400) as i64;
    conn.execute(
        "INSERT INTO analysis_vault_config(
            library_id, kdf_algorithm, m_cost, t_cost, p_cost, salt_hex,
            wrapped_key_pass, touch_id_enabled, bio_salt_hex, wrapped_key_bio, auto_lock_secs, updated_at
         ) VALUES(?1, 'argon2id', ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
        params![
            library_id, ARGON2_M_COST as i64, ARGON2_T_COST as i64, ARGON2_P_COST as i64,
            salt_hex, wrapped_pass, i64::from(enable_touch_id), bio_salt, wrapped_bio, ttl, now
        ],
    )?;
    Ok(master_key)
}

/// 原子加密单个文件到 `.pvault`，写完落盘后才允许移除明文。格式：`POTAGSVAULT1|<aad>\0<24B nonce><AEAD ct>`
pub fn encrypt_file_atomic(master_key: &[u8; 32], src: &Path, dst: &Path, aad: &str) -> Result<u64> {
    let plaintext = fs::read(src).with_context(|| format!("读取待加密原件失败: {}", src.display()))?;
    let mut nonce = [0u8; 24];
    OsRng.fill_bytes(&mut nonce);
    let header = format!("{VAULT_FILE_MAGIC}|{aad}");
    let cipher = XChaCha20Poly1305::new_from_slice(master_key).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let ct = cipher
        .encrypt(XNonce::from_slice(&nonce), Payload { msg: &plaintext, aad: header.as_bytes() })
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = dst.with_extension("pvault.tmp");
    let mut f = File::create(&tmp)?;
    f.write_all(header.as_bytes())?;
    f.write_all(&[0])?;
    f.write_all(&nonce)?;
    f.write_all(&ct)?;
    f.sync_all()?;
    drop(f);
    fs::rename(&tmp, dst)?;
    // 二次校验落盘密文 AEAD 完整性，确保删除明文前 100% 可无损解密
    let verified = decrypt_file_bytes(master_key, dst, aad)?;
    ensure!(verified.len() == plaintext.len(), "CRYPTO_AUTH_FAILED");
    Ok(plaintext.len() as u64)
}

pub fn decrypt_file_bytes(master_key: &[u8; 32], src: &Path, expected_aad: &str) -> Result<Vec<u8>> {
    let raw = fs::read(src).with_context(|| format!("读取保险箱密文失败: {}", src.display()))?;
    let nul = raw.iter().position(|&b| b == 0).ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if raw.len() < nul + 1 + 24 + 16 {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let header_bytes = &raw[..nul];
    let expected_header = format!("{VAULT_FILE_MAGIC}|{expected_aad}");
    if header_bytes != expected_header.as_bytes() {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let nonce = &raw[nul + 1..nul + 25];
    let ct = &raw[nul + 25..];
    let cipher = XChaCha20Poly1305::new_from_slice(master_key).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    cipher
        .decrypt(XNonce::from_slice(nonce), Payload { msg: ct, aad: header_bytes })
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))
}

pub fn decrypt_file_atomic(master_key: &[u8; 32], src: &Path, dst: &Path, expected_aad: &str) -> Result<u64> {
    let plain = decrypt_file_bytes(master_key, src, expected_aad)?;
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = dst.with_extension("potags-restore.tmp");
    let mut f = File::create(&tmp)?;
    f.write_all(&plain)?;
    f.sync_all()?;
    drop(f);
    fs::rename(&tmp, dst)?;
    Ok(plain.len() as u64)
}
