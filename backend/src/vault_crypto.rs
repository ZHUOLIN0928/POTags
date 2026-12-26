use anyhow::{anyhow, ensure, Context, Result};
use argon2::{Algorithm, Argon2, Params, Version};
use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    XChaCha20Poly1305, XNonce,
};
use rand::{rngs::OsRng, RngCore};
use rusqlite::{params, Connection, OptionalExtension};
use std::{
    collections::HashMap, fs::{self, File}, io::{BufReader, BufWriter, Read, Write},
    ops::{Deref, DerefMut}, path::{Path, PathBuf},
    sync::{atomic::{compiler_fence, Ordering}, Mutex, OnceLock},
    time::{Duration, Instant},
};

const VAULT_FILE_MAGIC: &str = "POTAGSVAULT1";
const VAULT_STREAM_MAGIC: &str = "POTAGSVAULT2";
const VAULT_STREAM_CHUNK_BYTES: usize = 4 * 1024 * 1024;
const MAX_INMEM_VAULT_BYTES: u64 = 64 * 1024 * 1024;
const WRAP_AAD: &[u8] = b"POTAGS_VAULT_MASTER_KEY_WRAP_V1";
const RECOVERY_PREFIX: &str = "POTAGS-VLT";
const RECOVERY_COMPACT_PREFIX: &str = "POTAGSVLT";
const RECOVERY_KDF_DOMAIN: &[u8] = b"POTAGS_VAULT_RECOVERY_KDF_V1\0";
const RECOVERY_SALT_DOMAIN: &[u8] = b"potags-vlt-rec-salt-v1:";
const RECOVERY_CHK_DOMAIN: &[u8] = b"potags-vlt-rec-chk-v1:";
const RECOVERY_FP_DOMAIN: &[u8] = b"potags-vlt-rec-fp-v1:";
pub(crate) const ARGON2_M_COST: u32 = 19_456;
pub(crate) const ARGON2_T_COST: u32 = 2;
pub(crate) const ARGON2_P_COST: u32 = 1;
const DEFAULT_AUTO_LOCK_SECS: u64 = 600;

/// 内存敏感密钥字节清零（volatile 写入 + 编译器屏障，防止优化器消除）。
pub(crate) fn zeroize_bytes(buf: &mut [u8]) {
    for b in buf.iter_mut() {
        unsafe { std::ptr::write_volatile(b, 0) };
    }
    compiler_fence(Ordering::SeqCst);
}

/// 持有 32 字节密钥并在 Drop 时立即清零；Debug 输出固定脱敏。
pub struct ZeroizingKey(pub [u8; 32]);

impl Deref for ZeroizingKey {
    type Target = [u8; 32];
    fn deref(&self) -> &Self::Target { &self.0 }
}
impl Drop for ZeroizingKey {
    fn drop(&mut self) { zeroize_bytes(&mut self.0); }
}
impl std::fmt::Debug for ZeroizingKey {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str("[REDACTED_KEY]") }
}

/// 持有可变字节缓冲并在 Drop 时清零，防止早退路径残留明文。
pub(crate) struct ZeroizingVec(pub Vec<u8>);
impl Deref for ZeroizingVec { type Target = [u8]; fn deref(&self) -> &[u8] { &self.0 } }
impl DerefMut for ZeroizingVec { fn deref_mut(&mut self) -> &mut [u8] { &mut self.0 } }
impl Drop for ZeroizingVec { fn drop(&mut self) { zeroize_bytes(&mut self.0); } }

pub struct RecoveryWrap {
    pub salt_hex: String, pub blob: Vec<u8>, pub m_cost: u32, pub t_cost: u32, pub p_cost: u32,
}

fn set_mode(path: &Path, mode: u32) {
    #[cfg(unix)]
    { use std::os::unix::fs::PermissionsExt; let _ = fs::set_permissions(path, fs::Permissions::from_mode(mode)); }
    #[cfg(not(unix))]
    let _ = (path, mode);
}

pub(crate) fn set_private_dir_mode(path: &Path) { set_mode(path, 0o700); }
pub(crate) fn set_private_file_mode(path: &Path) { set_mode(path, 0o600); }

fn ensure_private_parent(dst: &Path) -> Result<()> {
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent)?;
        set_private_dir_mode(parent);
    }
    Ok(())
}

fn create_private_file(path: &Path) -> std::io::Result<File> {
    let mut opts = fs::OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut opts, 0o600);
    let f = opts.open(path)?;
    set_private_file_mode(path);
    Ok(f)
}

fn aead_cipher(key: &[u8; 32]) -> Result<XChaCha20Poly1305> {
    XChaCha20Poly1305::new_from_slice(key).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))
}

fn aead_wrap_key(kek: &[u8; 32], master_key: &[u8; 32], aad: &[u8]) -> Result<Vec<u8>> {
    let mut nonce = [0u8; 24];
    OsRng.fill_bytes(&mut nonce);
    let ct = aead_cipher(kek)?
        .encrypt(XNonce::from_slice(&nonce), Payload { msg: master_key, aad })
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let mut blob = Vec::with_capacity(24 + ct.len());
    blob.extend_from_slice(&nonce);
    blob.extend_from_slice(&ct);
    Ok(blob)
}

fn aead_unwrap_key(kek: &[u8; 32], blob: &[u8], aad: &[u8]) -> Result<ZeroizingKey> {
    if blob.len() < 24 + 32 + 16 { return Err(anyhow!("CRYPTO_AUTH_FAILED")); }
    let plain = ZeroizingVec(aead_cipher(kek)?
        .decrypt(XNonce::from_slice(&blob[..24]), Payload { msg: &blob[24..], aad })
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?);
    if plain.len() != 32 { return Err(anyhow!("CRYPTO_AUTH_FAILED")); }
    let mut key = ZeroizingKey([0u8; 32]);
    key.0.copy_from_slice(&plain);
    Ok(key)
}

fn unique_tmp_path(dst: &Path, tag: &str) -> PathBuf {
    let fname = dst.file_name().and_then(|s| s.to_str()).unwrap_or("vault");
    dst.with_file_name(format!(".{fname}.{tag}.{}.tmp", uuid::Uuid::new_v4().simple()))
}

fn with_atomic_tmp<T, F: FnOnce(&Path) -> Result<T>>(dst: &Path, tag: &str, private_parent: bool, f: F) -> Result<T> {
    if private_parent { ensure_private_parent(dst)?; }
    else if let Some(parent) = dst.parent() { fs::create_dir_all(parent)?; }
    let tmp = unique_tmp_path(dst, tag);
    let res = (|| -> Result<T> {
        let out = f(&tmp)?;
        fs::rename(&tmp, dst)?;
        if private_parent { set_private_file_mode(dst); }
        Ok(out)
    })();
    if res.is_err() { let _ = fs::remove_file(&tmp); }
    res
}

#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn potags_biometric_type() -> i32;
    fn potags_biometric_verify(reason_utf8: *const std::ffi::c_char, timeout_sec: u32) -> bool;
}

pub fn biometric_type_name() -> &'static str {
    #[cfg(target_os = "macos")]
    { match unsafe { potags_biometric_type() } { 1 => "touch_id", 2 => "face_id", 3 => "optic_id", _ => "none" } }
    #[cfg(not(target_os = "macos"))]
    { "none" }
}

pub fn verify_system_biometric(reason: &str) -> bool {
    #[cfg(target_os = "macos")]
    { std::ffi::CString::new(reason).is_ok_and(|c| unsafe { potags_biometric_verify(c.as_ptr(), 30) }) }
    #[cfg(not(target_os = "macos"))]
    { let _ = reason; false }
}

struct UnlockedVault { master_key: [u8; 32], last_used: Instant, ttl: Duration, preview_dir: Option<PathBuf> }
impl Drop for UnlockedVault {
    fn drop(&mut self) {
        zeroize_bytes(&mut self.master_key);
        if let Some(ref dir) = self.preview_dir { let _ = fs::remove_dir_all(dir); }
    }
}

static SESSIONS: OnceLock<Mutex<HashMap<String, UnlockedVault>>> = OnceLock::new();
fn sessions() -> &'static Mutex<HashMap<String, UnlockedVault>> { SESSIONS.get_or_init(|| Mutex::new(HashMap::new())) }

pub fn session_key(db_path: &Path, library_id: &str) -> String { format!("{}::{library_id}", db_path.display()) }

pub fn purge_expired_sessions() {
    sessions().lock().unwrap_or_else(|e| e.into_inner()).retain(|_, e| e.last_used.elapsed() <= e.ttl);
}

pub fn is_unlocked(sess_key: &str) -> bool {
    let mut map = sessions().lock().unwrap_or_else(|e| e.into_inner());
    map.retain(|_, e| e.last_used.elapsed() <= e.ttl);
    map.contains_key(sess_key)
}

pub fn active_master_key(sess_key: &str) -> Result<ZeroizingKey> {
    let mut map = sessions().lock().unwrap_or_else(|e| e.into_inner());
    map.retain(|_, e| e.last_used.elapsed() <= e.ttl);
    let entry = map.get_mut(sess_key).ok_or_else(|| anyhow!("VAULT_LOCKED"))?;
    entry.last_used = Instant::now();
    Ok(ZeroizingKey(entry.master_key))
}

pub fn cache_unlocked_key(sess_key: &str, key: [u8; 32], ttl_secs: u64, preview_dir: PathBuf) {
    let entry = UnlockedVault {
        master_key: key, last_used: Instant::now(),
        ttl: Duration::from_secs(ttl_secs.clamp(30, 86_400)), preview_dir: Some(preview_dir),
    };
    sessions().lock().unwrap_or_else(|e| e.into_inner()).insert(sess_key.to_string(), entry);
}

pub fn lock_session(sess_key: &str) -> bool {
    let mut map = sessions().lock().unwrap_or_else(|e| e.into_inner());
    map.retain(|_, e| e.last_used.elapsed() <= e.ttl);
    map.remove(sess_key).is_some()
}

fn derive_kek_bytes(secret: &[u8], salt: &[u8], m_cost: u32, t_cost: u32, p_cost: u32) -> Result<ZeroizingKey> {
    if !(8..=262_144).contains(&m_cost) || !(1..=16).contains(&t_cost) || !(1..=8).contains(&p_cost) {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let params = Params::new(m_cost, t_cost, p_cost, Some(32)).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let mut kek = ZeroizingKey([0u8; 32]);
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
        .hash_password_into(secret, salt, &mut kek.0)
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    Ok(kek)
}

pub fn derive_kek(secret: &str, salt: &[u8], m_cost: u32, t_cost: u32, p_cost: u32) -> Result<ZeroizingKey> {
    derive_kek_bytes(secret.as_bytes(), salt, m_cost, t_cost, p_cost)
}

pub fn wrap_master_key_with_costs(
    master_key: &[u8; 32], secret: &str, m_cost: u32, t_cost: u32, p_cost: u32,
) -> Result<(String, Vec<u8>)> {
    let mut salt_raw = [0u8; 16];
    OsRng.fill_bytes(&mut salt_raw);
    let salt_hex = hex::encode(salt_raw);
    let kek = derive_kek_bytes(secret.as_bytes(), salt_hex.as_bytes(), m_cost, t_cost, p_cost)?;
    Ok((salt_hex, aead_wrap_key(&kek, master_key, WRAP_AAD)?))
}

pub fn wrap_master_key(master_key: &[u8; 32], secret: &str) -> Result<(String, Vec<u8>)> {
    wrap_master_key_with_costs(master_key, secret, ARGON2_M_COST, ARGON2_T_COST, ARGON2_P_COST)
}

pub fn unwrap_master_key(
    blob: &[u8], secret: &str, salt_hex: &str, m_cost: u32, t_cost: u32, p_cost: u32,
) -> Result<ZeroizingKey> {
    if blob.len() < 24 + 32 + 16 { return Err(anyhow!("CRYPTO_AUTH_FAILED")); }
    let kek = derive_kek_bytes(secret.as_bytes(), salt_hex.as_bytes(), m_cost, t_cost, p_cost)?;
    aead_unwrap_key(&kek, blob, WRAP_AAD)
}

fn blake3_domain(domain: &[u8], raw: &[u8; 32]) -> blake3::Hash {
    let mut hasher = blake3::Hasher::new();
    hasher.update(domain).update(raw);
    hasher.finalize()
}

fn recovery_checksum(raw: &[u8; 32]) -> [u8; 2] {
    let h = blake3_domain(RECOVERY_CHK_DOMAIN, raw);
    [h.as_bytes()[0], h.as_bytes()[1]]
}

pub fn recovery_key_fingerprint(raw: &[u8; 32]) -> String {
    blake3_domain(RECOVERY_FP_DOMAIN, raw).to_hex()[..16].to_string()
}

/// 将 256-bit 原始恢复密钥编码为 `POTAGS-VLT-XXXX-...`（16 组数据 + 1 组 16-bit BLAKE3 校验位）。
pub fn format_vault_recovery_key(raw: &[u8; 32]) -> String {
    let full = format!("{}{}", hex::encode_upper(raw), hex::encode_upper(recovery_checksum(raw)));
    let groups: Vec<&str> = (0..17).map(|i| &full[i * 4..(i + 1) * 4]).collect();
    format!("{RECOVERY_PREFIX}-{}", groups.join("-"))
}

/// 生成新的 256-bit CSPRNG 恢复密钥，返回 `(可读明文, 内存清零原始字节, 非可逆指纹)`。
pub fn generate_recovery_key() -> (String, ZeroizingKey, String) {
    let mut raw = ZeroizingKey([0u8; 32]);
    OsRng.fill_bytes(&mut raw.0);
    let text = format_vault_recovery_key(&raw);
    let fp = recovery_key_fingerprint(&raw);
    (text, raw, fp)
}

/// 归一化并校验恢复密钥：忽略空白字符、大小写和连字符，严格核验前缀、长度与恒定时间校验位。
pub fn parse_vault_recovery_key(input: &str) -> Result<ZeroizingKey> {
    let mut cleaned: String = input
        .chars()
        .filter(|c| !c.is_whitespace() && *c != '-')
        .map(|c| c.to_ascii_uppercase())
        .collect();
    let res = (|| -> Result<ZeroizingKey> {
        let hex_part = cleaned.strip_prefix(RECOVERY_COMPACT_PREFIX).ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
        ensure!(hex_part.len() == 68 && hex_part.bytes().all(|b| b.is_ascii_hexdigit()), "CRYPTO_AUTH_FAILED");
        let mut decoded = hex::decode(hex_part).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
        let mut raw = ZeroizingKey([0u8; 32]);
        raw.0.copy_from_slice(&decoded[..32]);
        let chk = recovery_checksum(&raw);
        let ok = ((decoded[32] ^ chk[0]) | (decoded[33] ^ chk[1])) == 0;
        zeroize_bytes(&mut decoded);
        ensure!(ok, "CRYPTO_AUTH_FAILED");
        Ok(raw)
    })();
    zeroize_bytes(unsafe { cleaned.as_bytes_mut() });
    res
}

pub fn recovery_wrap_aad(library_id: &str, key_version: u32, salt_hex: &str) -> Vec<u8> {
    format!("POTAGS_VAULT_RECOVERY_KEY_WRAP_V1|lib={library_id}|ver={key_version}|salt={salt_hex}").into_bytes()
}

fn derive_recovery_kek(raw_key: &[u8; 32], salt_hex: &str, m_cost: u32, t_cost: u32, p_cost: u32) -> Result<ZeroizingKey> {
    let mut salt_raw = hex::decode(salt_hex).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if salt_raw.len() != 32 { zeroize_bytes(&mut salt_raw); return Err(anyhow!("CRYPTO_AUTH_FAILED")); }
    let mut kdf_secret = Vec::with_capacity(RECOVERY_KDF_DOMAIN.len() + 32);
    kdf_secret.extend_from_slice(RECOVERY_KDF_DOMAIN);
    kdf_secret.extend_from_slice(raw_key);
    let mut kdf_salt = Vec::with_capacity(RECOVERY_SALT_DOMAIN.len() + 32);
    kdf_salt.extend_from_slice(RECOVERY_SALT_DOMAIN);
    kdf_salt.extend_from_slice(&salt_raw);
    let kek = derive_kek_bytes(&kdf_secret, &kdf_salt, m_cost, t_cost, p_cost);
    zeroize_bytes(&mut kdf_secret);
    zeroize_bytes(&mut kdf_salt);
    zeroize_bytes(&mut salt_raw);
    kek
}

/// 独立域分离 KDF（Argon2id + 32B 独立盐）+ 绑定 `library_id`/`key_version`/`salt_hex` AAD 包裹主 DEK。
pub fn wrap_master_key_with_recovery(
    master_key: &[u8; 32], raw_recovery_key: &[u8; 32], library_id: &str, key_version: u32,
) -> Result<RecoveryWrap> {
    ensure!(!library_id.is_empty() && key_version >= 1, "INVALID_PARAMS");
    let mut salt_raw = [0u8; 32];
    OsRng.fill_bytes(&mut salt_raw);
    let salt_hex = hex::encode(salt_raw);
    let kek = derive_recovery_kek(raw_recovery_key, &salt_hex, ARGON2_M_COST, ARGON2_T_COST, ARGON2_P_COST)?;
    let blob = aead_wrap_key(&kek, master_key, &recovery_wrap_aad(library_id, key_version, &salt_hex))?;
    Ok(RecoveryWrap { salt_hex, blob, m_cost: ARGON2_M_COST, t_cost: ARGON2_T_COST, p_cost: ARGON2_P_COST })
}

#[allow(clippy::too_many_arguments)]
pub fn unwrap_master_key_with_recovery(
    blob: &[u8], raw_recovery_key: &[u8; 32], salt_hex: &str,
    library_id: &str, key_version: u32, m_cost: u32, t_cost: u32, p_cost: u32,
) -> Result<ZeroizingKey> {
    if blob.len() != 24 + 32 + 16 || library_id.is_empty() || key_version < 1 {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let kek = derive_recovery_kek(raw_recovery_key, salt_hex, m_cost, t_cost, p_cost)?;
    aead_unwrap_key(&kek, blob, &recovery_wrap_aad(library_id, key_version, salt_hex))
}

pub fn setup_vault_config(
    conn: &Connection, library_id: &str, passphrase: &str,
    enable_touch_id: bool, biometric_secret: Option<&str>, auto_lock_secs: Option<u64>, now: &str,
) -> Result<ZeroizingKey> {
    ensure!(passphrase.len() >= 4, "INVALID_PARAMS");
    let exists: Option<i64> = conn
        .query_row("SELECT 1 FROM analysis_vault_config WHERE library_id = ?1", [library_id], |r| r.get(0))
        .optional()?;
    ensure!(exists.is_none(), "MERGE_CONFLICT");
    let mut master_key = ZeroizingKey([0u8; 32]);
    OsRng.fill_bytes(&mut master_key.0);
    let (salt_hex, wrapped_pass) = wrap_master_key(&master_key, passphrase)?;
    let (bio_salt, wrapped_bio) = match biometric_secret.filter(|s| !s.is_empty()) {
        Some(sec) if enable_touch_id => { let (s, b) = wrap_master_key(&master_key, sec)?; (Some(s), Some(b)) }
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
    let idx = index.to_le_bytes();
    for i in 0..8 { n[16 + i] ^= idx[i]; }
    n
}

fn chunk_aad(header: &[u8], index: u64, is_final: bool) -> Vec<u8> {
    let mut aad = Vec::with_capacity(header.len() + 9);
    aad.extend_from_slice(header);
    aad.extend_from_slice(&index.to_le_bytes());
    aad.push(u8::from(is_final));
    aad
}

/// 原子加密单个文件到 `.pvault`（`<= 4 MiB` 用 `POTAGSVAULT1`，`> 4 MiB` 用流式 `POTAGSVAULT2`）。
pub fn encrypt_file_atomic(master_key: &[u8; 32], src: &Path, dst: &Path, aad: &str) -> Result<u64> {
    let file_len = fs::metadata(src).with_context(|| format!("读取待加密原件失败: {}", src.display()))?.len();
    if file_len > VAULT_STREAM_CHUNK_BYTES as u64 {
        return encrypt_file_streaming_atomic(master_key, src, dst, aad, VAULT_STREAM_CHUNK_BYTES);
    }
    let plaintext = ZeroizingVec(fs::read(src).with_context(|| format!("读取待加密原件失败: {}", src.display()))?);
    let mut nonce = [0u8; 24];
    OsRng.fill_bytes(&mut nonce);
    let header = format!("{VAULT_FILE_MAGIC}|{aad}");
    let ct = aead_cipher(master_key)?
        .encrypt(XNonce::from_slice(&nonce), Payload { msg: &plaintext, aad: header.as_bytes() })
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    with_atomic_tmp(dst, "pvault", true, |tmp| {
        let mut f = create_private_file(tmp)?;
        f.write_all(header.as_bytes())?;
        f.write_all(&[0])?;
        f.write_all(&nonce)?;
        f.write_all(&ct)?;
        f.sync_all()?;
        drop(f);
        let verified = ZeroizingVec(decrypt_file_bytes(master_key, tmp, aad)?);
        ensure!(verified.len() == plaintext.len(), "CRYPTO_AUTH_FAILED");
        Ok(plaintext.len() as u64)
    })
}

pub fn encrypt_file_streaming_atomic(
    master_key: &[u8; 32], src: &Path, dst: &Path, aad: &str, chunk_size: usize,
) -> Result<u64> {
    let chunk_size = chunk_size.clamp(1024, VAULT_STREAM_CHUNK_BYTES);
    let mut base_nonce = [0u8; 24];
    OsRng.fill_bytes(&mut base_nonce);
    let header = format!("{VAULT_STREAM_MAGIC}|{aad}");
    let cipher = aead_cipher(master_key)?;
    with_atomic_tmp(dst, "pvault", true, |tmp| {
        let mut reader = BufReader::new(File::open(src).with_context(|| format!("读取待加密原件失败: {}", src.display()))?);
        let mut writer = BufWriter::new(create_private_file(tmp)?);
        writer.write_all(header.as_bytes())?;
        writer.write_all(&[0])?;
        writer.write_all(&base_nonce)?;
        let (mut buf, mut next_buf) = (ZeroizingVec(vec![0u8; chunk_size]), ZeroizingVec(vec![0u8; chunk_size]));
        let mut cur_len = read_full_or_eof(&mut reader, &mut buf)?;
        let (mut chunk_idx, mut total) = (0u64, 0u64);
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
            if is_final { break; }
            std::mem::swap(&mut buf, &mut next_buf);
            cur_len = next_len;
            chunk_idx += 1;
        }
        writer.flush()?;
        writer.get_ref().sync_all()?;
        drop(writer);
        let verified_len = decrypt_stream_to_sink(master_key, tmp, aad, &mut std::io::sink())?;
        ensure!(verified_len == total, "CRYPTO_AUTH_FAILED");
        Ok(total)
    })
}

fn read_full_or_eof<R: Read>(reader: &mut R, buf: &mut [u8]) -> Result<usize> {
    let mut filled = 0usize;
    while filled < buf.len() {
        let n = reader.read(&mut buf[filled..])?;
        if n == 0 { break; }
        filled += n;
    }
    Ok(filled)
}

fn decrypt_stream_to_sink<W: Write>(master_key: &[u8; 32], src: &Path, expected_aad: &str, out: &mut W) -> Result<u64> {
    let mut reader = BufReader::new(File::open(src).with_context(|| format!("读取保险箱密文失败: {}", src.display()))?);
    let (mut header_bytes, mut b) = (Vec::new(), [0u8; 1]);
    loop {
        if reader.read(&mut b)? == 0 || header_bytes.len() > 4096 { return Err(anyhow!("CRYPTO_AUTH_FAILED")); }
        if b[0] == 0 { break; }
        header_bytes.push(b[0]);
    }
    if header_bytes != format!("{VAULT_STREAM_MAGIC}|{expected_aad}").as_bytes() {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let mut base_nonce = [0u8; 24];
    reader.read_exact(&mut base_nonce).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let cipher = aead_cipher(master_key)?;
    let (mut chunk_idx, mut total, mut ct_buf) = (0u64, 0u64, Vec::new());
    loop {
        let mut frame = [0u8; 5];
        reader.read_exact(&mut frame).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
        let is_final = match frame[0] { 0 => false, 1 => true, _ => return Err(anyhow!("CRYPTO_AUTH_FAILED")) };
        let ct_len = u32::from_le_bytes([frame[1], frame[2], frame[3], frame[4]]) as usize;
        if ct_len < 16 || ct_len > VAULT_STREAM_CHUNK_BYTES + 1024 { return Err(anyhow!("CRYPTO_AUTH_FAILED")); }
        ct_buf.resize(ct_len, 0);
        reader.read_exact(&mut ct_buf).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
        let nonce = chunk_nonce(&base_nonce, chunk_idx);
        let c_aad = chunk_aad(&header_bytes, chunk_idx, is_final);
        let plain = ZeroizingVec(cipher
            .decrypt(XNonce::from_slice(&nonce), Payload { msg: &ct_buf, aad: &c_aad })
            .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?);
        out.write_all(&plain)?;
        total += plain.len() as u64;
        if is_final {
            let mut trailing = [0u8; 1];
            if reader.read(&mut trailing)? != 0 { return Err(anyhow!("CRYPTO_AUTH_FAILED")); }
            break;
        }
        chunk_idx += 1;
    }
    Ok(total)
}

fn is_stream_vault_file(src: &Path) -> Result<bool> {
    let mut f = File::open(src).with_context(|| format!("读取保险箱密文失败: {}", src.display()))?;
    let mut prefix = [0u8; 13];
    Ok(f.read(&mut prefix)? == 13 && &prefix == b"POTAGSVAULT2|")
}

pub fn decrypt_file_bytes(master_key: &[u8; 32], src: &Path, expected_aad: &str) -> Result<Vec<u8>> {
    let file_len = fs::metadata(src).with_context(|| format!("读取保险箱密文失败: {}", src.display()))?.len();
    ensure!(file_len <= MAX_INMEM_VAULT_BYTES, "CRYPTO_AUTH_FAILED");
    if is_stream_vault_file(src)? {
        let mut out = ZeroizingVec(Vec::new());
        decrypt_stream_to_sink(master_key, src, expected_aad, &mut out.0)?;
        return Ok(std::mem::take(&mut out.0));
    }
    let raw = fs::read(src).with_context(|| format!("读取保险箱密文失败: {}", src.display()))?;
    let nul = raw.iter().position(|&b| b == 0).ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if raw.len() < nul + 1 + 24 + 16 || &raw[..nul] != format!("{VAULT_FILE_MAGIC}|{expected_aad}").as_bytes() {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    aead_cipher(master_key)?
        .decrypt(XNonce::from_slice(&raw[nul + 1..nul + 25]), Payload { msg: &raw[nul + 25..], aad: &raw[..nul] })
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))
}

pub fn decrypt_file_atomic_mode(
    master_key: &[u8; 32], src: &Path, dst: &Path, expected_aad: &str, private_parent: bool,
) -> Result<u64> {
    with_atomic_tmp(dst, "potags-restore", private_parent, |tmp| {
        let mut f = BufWriter::new(if private_parent { create_private_file(tmp)? } else { File::create(tmp)? });
        if is_stream_vault_file(src)? {
            let n = decrypt_stream_to_sink(master_key, src, expected_aad, &mut f)?;
            f.flush()?; f.get_ref().sync_all()?; Ok(n)
        } else {
            let plain = ZeroizingVec(decrypt_file_bytes(master_key, src, expected_aad)?);
            f.write_all(&plain)?; f.flush()?; f.get_ref().sync_all()?; Ok(plain.len() as u64)
        }
    })
}

pub fn decrypt_file_atomic(master_key: &[u8; 32], src: &Path, dst: &Path, expected_aad: &str) -> Result<u64> {
    decrypt_file_atomic_mode(master_key, src, dst, expected_aad, true)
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
