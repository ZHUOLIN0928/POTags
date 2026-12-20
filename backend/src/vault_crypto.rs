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
    io::{BufReader, BufWriter, Read, Write},
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

const VAULT_FILE_MAGIC: &str = "POTAGSVAULT1";
const VAULT_STREAM_MAGIC: &str = "POTAGSVAULT2";
const VAULT_STREAM_CHUNK_BYTES: usize = 4 * 1024 * 1024;
const MAX_INMEM_VAULT_BYTES: u64 = 64 * 1024 * 1024;
const WRAP_AAD: &[u8] = b"POTAGS_VAULT_MASTER_KEY_WRAP_V1";
const ARGON2_M_COST: u32 = 19_456;
const ARGON2_T_COST: u32 = 2;
const ARGON2_P_COST: u32 = 1;
const DEFAULT_AUTO_LOCK_SECS: u64 = 600;

pub(crate) fn set_private_dir_mode(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o700));
    }
    #[cfg(not(unix))]
    let _ = path;
}

pub(crate) fn set_private_file_mode(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    }
    #[cfg(not(unix))]
    let _ = path;
}

fn create_private_file(path: &Path) -> std::io::Result<File> {
    let mut opts = fs::OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let f = opts.open(path)?;
    set_private_file_mode(path);
    Ok(f)
}

fn unique_tmp_path(dst: &Path, tag: &str) -> PathBuf {
    let fname = dst.file_name().and_then(|s| s.to_str()).unwrap_or("vault");
    dst.with_file_name(format!(".{fname}.{tag}.{}.tmp", uuid::Uuid::new_v4().simple()))
}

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
    let mut map = sessions().lock().unwrap_or_else(|e| e.into_inner());
    if let Some(entry) = map.get(sess_key) {
        if entry.last_used.elapsed() <= entry.ttl {
            return true;
        }
    }
    map.remove(sess_key);
    false
}

pub fn active_master_key(sess_key: &str) -> Result<[u8; 32]> {
    let mut map = sessions().lock().unwrap_or_else(|e| e.into_inner());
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
    let mut map = sessions().lock().unwrap_or_else(|e| e.into_inner());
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
    sessions().lock().unwrap_or_else(|e| e.into_inner()).remove(sess_key).is_some()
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

fn chunk_nonce(base: &[u8; 24], index: u64) -> [u8; 24] {
    let mut n = *base;
    let idx_bytes = index.to_le_bytes();
    for i in 0..8 {
        n[16 + i] ^= idx_bytes[i];
    }
    n
}

fn chunk_aad(header: &[u8], index: u64, is_final: bool) -> Vec<u8> {
    let mut aad = Vec::with_capacity(header.len() + 9);
    aad.extend_from_slice(header);
    aad.extend_from_slice(&index.to_le_bytes());
    aad.push(u8::from(is_final));
    aad
}

/// 原子加密单个文件到 `.pvault`，写完落盘后才允许移除明文：
/// - `<= 4 MiB`：沿用单块 `POTAGSVAULT1|<aad>\0<24B nonce><AEAD ct>`；
/// - `> 4 MiB`（如 4K 视频 / ProRAW）：自动切换 4 MiB 分块流式 `POTAGSVAULT2` 恒定内存加解密与校验，严防 16GB OOM。
pub fn encrypt_file_atomic(master_key: &[u8; 32], src: &Path, dst: &Path, aad: &str) -> Result<u64> {
    let file_len = fs::metadata(src)
        .with_context(|| format!("读取待加密原件失败: {}", src.display()))?
        .len();
    if file_len > VAULT_STREAM_CHUNK_BYTES as u64 {
        return encrypt_file_streaming_atomic(master_key, src, dst, aad, VAULT_STREAM_CHUNK_BYTES);
    }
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
        set_private_dir_mode(parent);
    }
    let tmp = unique_tmp_path(dst, "pvault");
    let res = (|| -> Result<()> {
        let mut f = create_private_file(&tmp)?;
        f.write_all(header.as_bytes())?;
        f.write_all(&[0])?;
        f.write_all(&nonce)?;
        f.write_all(&ct)?;
        f.sync_all()?;
        drop(f);
        // 二次校验落盘密文 AEAD 完整性，确保覆盖目标与删除明文前 100% 可无损解密
        let verified = decrypt_file_bytes(master_key, &tmp, aad)?;
        ensure!(verified.len() == plaintext.len(), "CRYPTO_AUTH_FAILED");
        fs::rename(&tmp, dst)?;
        set_private_file_mode(dst);
        Ok(())
    })();
    if res.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    res?;
    Ok(plaintext.len() as u64)
}

pub fn encrypt_file_streaming_atomic(
    master_key: &[u8; 32],
    src: &Path,
    dst: &Path,
    aad: &str,
    chunk_size: usize,
) -> Result<u64> {
    let chunk_size = chunk_size.clamp(1024, VAULT_STREAM_CHUNK_BYTES);
    let mut base_nonce = [0u8; 24];
    OsRng.fill_bytes(&mut base_nonce);
    let header = format!("{VAULT_STREAM_MAGIC}|{aad}");
    let cipher = XChaCha20Poly1305::new_from_slice(master_key).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
        set_private_dir_mode(parent);
    }
    let tmp = unique_tmp_path(dst, "pvault");
    let res = (|| -> Result<u64> {
        let mut reader = BufReader::new(File::open(src).with_context(|| format!("读取待加密原件失败: {}", src.display()))?);
        let mut writer = BufWriter::new(create_private_file(&tmp)?);
        writer.write_all(header.as_bytes())?;
        writer.write_all(&[0])?;
        writer.write_all(&base_nonce)?;
        let mut buf = vec![0u8; chunk_size];
        let mut next_buf = vec![0u8; chunk_size];
        let mut cur_len = read_full_or_eof(&mut reader, &mut buf)?;
        let mut chunk_idx = 0u64;
        let mut total = 0u64;
        loop {
            let next_len = if cur_len == 0 { 0 } else { read_full_or_eof(&mut reader, &mut next_buf)? };
            let is_final = next_len == 0;
            let nonce = chunk_nonce(&base_nonce, chunk_idx);
            let c_aad = chunk_aad(header.as_bytes(), chunk_idx, is_final);
            let ct = cipher
                .encrypt(XNonce::from_slice(&nonce), Payload { msg: &buf[..cur_len], aad: &c_aad })
                .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
            writer.write_all(&[u8::from(is_final)])?;
            writer.write_all(&(ct.len() as u32).to_le_bytes())?;
            writer.write_all(&ct)?;
            total += cur_len as u64;
            if is_final {
                break;
            }
            std::mem::swap(&mut buf, &mut next_buf);
            cur_len = next_len;
            chunk_idx += 1;
        }
        writer.flush()?;
        writer.get_ref().sync_all()?;
        drop(writer);
        // 流式二次校验落盘密文 AEAD 完整性（恒定 4 MiB 内存，绝不整文件读入 RAM）
        let verified_len = decrypt_stream_to_sink(master_key, &tmp, aad, &mut std::io::sink())?;
        ensure!(verified_len == total, "CRYPTO_AUTH_FAILED");
        fs::rename(&tmp, dst)?;
        set_private_file_mode(dst);
        Ok(total)
    })();
    if res.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    res
}

fn read_full_or_eof<R: Read>(reader: &mut R, buf: &mut [u8]) -> Result<usize> {
    let mut filled = 0usize;
    while filled < buf.len() {
        let n = reader.read(&mut buf[filled..])?;
        if n == 0 {
            break;
        }
        filled += n;
    }
    Ok(filled)
}

fn decrypt_stream_to_sink<W: Write>(
    master_key: &[u8; 32],
    src: &Path,
    expected_aad: &str,
    out: &mut W,
) -> Result<u64> {
    let mut reader = BufReader::new(File::open(src).with_context(|| format!("读取保险箱密文失败: {}", src.display()))?);
    let mut header_bytes = Vec::new();
    let mut b = [0u8; 1];
    loop {
        if reader.read(&mut b)? == 0 || header_bytes.len() > 4096 {
            return Err(anyhow!("CRYPTO_AUTH_FAILED"));
        }
        if b[0] == 0 {
            break;
        }
        header_bytes.push(b[0]);
    }
    let expected_header = format!("{VAULT_STREAM_MAGIC}|{expected_aad}");
    if header_bytes != expected_header.as_bytes() {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let mut base_nonce = [0u8; 24];
    reader.read_exact(&mut base_nonce).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let cipher = XChaCha20Poly1305::new_from_slice(master_key).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let mut chunk_idx = 0u64;
    let mut total = 0u64;
    let mut ct_buf = Vec::new();
    loop {
        let mut frame = [0u8; 5];
        reader.read_exact(&mut frame).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
        let is_final = match frame[0] {
            0 => false,
            1 => true,
            _ => return Err(anyhow!("CRYPTO_AUTH_FAILED")),
        };
        let ct_len = u32::from_le_bytes([frame[1], frame[2], frame[3], frame[4]]) as usize;
        if ct_len < 16 || ct_len > VAULT_STREAM_CHUNK_BYTES + 1024 {
            return Err(anyhow!("CRYPTO_AUTH_FAILED"));
        }
        ct_buf.resize(ct_len, 0);
        reader.read_exact(&mut ct_buf).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
        let nonce = chunk_nonce(&base_nonce, chunk_idx);
        let c_aad = chunk_aad(&header_bytes, chunk_idx, is_final);
        let plain = cipher
            .decrypt(XNonce::from_slice(&nonce), Payload { msg: &ct_buf, aad: &c_aad })
            .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
        out.write_all(&plain)?;
        total += plain.len() as u64;
        if is_final {
            let mut trailing = [0u8; 1];
            if reader.read(&mut trailing)? != 0 {
                return Err(anyhow!("CRYPTO_AUTH_FAILED"));
            }
            break;
        }
        chunk_idx += 1;
    }
    Ok(total)
}

fn is_stream_vault_file(src: &Path) -> Result<bool> {
    let mut f = File::open(src).with_context(|| format!("读取保险箱密文失败: {}", src.display()))?;
    let mut prefix = [0u8; 13];
    let n = f.read(&mut prefix)?;
    Ok(n == 13 && &prefix == b"POTAGSVAULT2|")
}

pub fn decrypt_file_bytes(master_key: &[u8; 32], src: &Path, expected_aad: &str) -> Result<Vec<u8>> {
    let file_len = fs::metadata(src)
        .with_context(|| format!("读取保险箱密文失败: {}", src.display()))?
        .len();
    ensure!(file_len <= MAX_INMEM_VAULT_BYTES, "CRYPTO_AUTH_FAILED");
    if is_stream_vault_file(src)? {
        let mut out = Vec::new();
        decrypt_stream_to_sink(master_key, src, expected_aad, &mut out)?;
        return Ok(out);
    }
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
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
        set_private_dir_mode(parent);
    }
    let tmp = unique_tmp_path(dst, "potags-restore");
    let res = (|| -> Result<u64> {
        let written = if is_stream_vault_file(src)? {
            let mut f = BufWriter::new(create_private_file(&tmp)?);
            let n = decrypt_stream_to_sink(master_key, src, expected_aad, &mut f)?;
            f.flush()?;
            f.get_ref().sync_all()?;
            n
        } else {
            let plain = decrypt_file_bytes(master_key, src, expected_aad)?;
            let mut f = create_private_file(&tmp)?;
            f.write_all(&plain)?;
            f.sync_all()?;
            plain.len() as u64
        };
        fs::rename(&tmp, dst)?;
        set_private_file_mode(dst);
        Ok(written)
    })();
    if res.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    res
}

#[cfg(test)]
mod stream_tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn vault_v2_streaming_roundtrip_and_tamper_rejection() {
        let dir = tempdir().unwrap();
        let src = dir.path().join("big.bin");
        let enc = dir.path().join("big.pvault");
        let dec = dir.path().join("restored.bin");
        let payload: Vec<u8> = (0..(16_384 * 3 + 777)).map(|i| (i % 251) as u8).collect();
        fs::write(&src, &payload).unwrap();
        let key = [42u8; 32];
        let n = encrypt_file_streaming_atomic(&key, &src, &enc, "file|a|f|big.bin", 16_384).unwrap();
        assert_eq!(n as usize, payload.len());
        assert!(is_stream_vault_file(&enc).unwrap());
        decrypt_file_atomic(&key, &enc, &dec, "file|a|f|big.bin").unwrap();
        assert_eq!(fs::read(&dec).unwrap(), payload);

        // 篡改单字节必须触发 AEAD 失败
        let mut tampered = fs::read(&enc).unwrap();
        let last = tampered.len() - 1;
        tampered[last] ^= 0xFF;
        fs::write(&enc, &tampered).unwrap();
        assert!(decrypt_file_atomic(&key, &enc, &dec, "file|a|f|big.bin").is_err());
    }
}
