use crate::{
    db::Database,
    engine::{asset_json_from_row, Engine},
    query_ops::{collect_json, ensure_library, ensure_library_conn, resolve_alias, ASSET_COLS, ASSET_JOIN, LIBRARY_SCOPE},
    vault_crypto::{
        active_master_key, biometric_type_name, cache_unlocked_key, decrypt_file_atomic,
        generate_recovery_key as gen_recovery_material, is_unlocked, lock_session,
        parse_vault_recovery_key, purge_expired_sessions, session_key, set_private_dir_mode,
        setup_vault_config, unwrap_master_key, unwrap_master_key_with_recovery,
        verify_system_biometric, wrap_master_key_with_costs, wrap_master_key_with_recovery,
        ARGON2_M_COST, ARGON2_P_COST, ARGON2_T_COST,
    },
};
use anyhow::{anyhow, ensure, Result};
use rusqlite::{params, Connection, OptionalExtension};
use serde::Serialize;
use serde_json::{json, Value};
use std::{
    collections::{HashMap, HashSet},
    fs,
    path::{Component, Path, PathBuf},
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

const RECOVERY_CONFIG_COLS: &[(&str, &str)] = &[
    ("recovery_salt_hex", "TEXT"),
    ("wrapped_key_recovery", "BLOB"),
    ("recovery_key_version", "INTEGER"),
    ("recovery_key_fingerprint", "TEXT"),
    ("recovery_key_updated_at", "TEXT"),
    ("recovery_m_cost", "INTEGER"),
    ("recovery_t_cost", "INTEGER"),
    ("recovery_p_cost", "INTEGER"),
];

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct RecoveryKeyStatus {
    pub library_id: String,
    pub configured: bool,
    pub has_recovery_key: bool,
    pub fingerprint: Option<String>,
    pub updated_at: Option<String>,
    pub key_version: Option<u32>,
}

#[derive(Serialize)]
pub struct RecoveryKeyIssued {
    pub library_id: String,
    /// 明文恢复密钥（仅返回一次，不落盘、不写入日志）。
    pub recovery_key: String,
    pub fingerprint: String,
    pub updated_at: String,
    pub key_version: u32,
    pub rotated: bool,
}

impl std::fmt::Debug for RecoveryKeyIssued {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("RecoveryKeyIssued")
            .field("library_id", &self.library_id)
            .field("recovery_key", &"[REDACTED]")
            .field("fingerprint", &self.fingerprint)
            .field("updated_at", &self.updated_at)
            .field("key_version", &self.key_version)
            .field("rotated", &self.rotated)
            .finish()
    }
}

#[derive(Debug, Clone, Serialize, PartialEq, Eq)]
pub struct RecoveryResult {
    pub library_id: String,
    pub recovered: bool,
    pub locked: bool,
    pub auto_lock_secs: i64,
    pub key_version: u32,
}

static UNLOCK_FAILURES: OnceLock<Mutex<HashMap<String, (u32, Instant)>>> = OnceLock::new();

fn unlock_failures() -> &'static Mutex<HashMap<String, (u32, Instant)>> {
    UNLOCK_FAILURES.get_or_init(|| Mutex::new(HashMap::new()))
}

fn check_unlock_backoff(sess: &str) -> Result<()> {
    let map = unlock_failures().lock().unwrap_or_else(|e| e.into_inner());
    if let Some(&(fails, last)) = map.get(sess) {
        if fails >= 5 {
            let wait = Duration::from_secs((1u64 << (fails - 4).min(6)).min(60));
            if last.elapsed() < wait {
                return Err(anyhow!("CRYPTO_AUTH_FAILED"));
            }
        }
    }
    Ok(())
}

fn record_unlock_failure(sess: &str) {
    let mut map = unlock_failures().lock().unwrap_or_else(|e| e.into_inner());
    let entry = map.entry(sess.to_string()).or_insert((0, Instant::now()));
    entry.0 = entry.0.saturating_add(1);
    entry.1 = Instant::now();
}

fn clear_unlock_failure(sess: &str) {
    unlock_failures().lock().unwrap_or_else(|e| e.into_inner()).remove(sess);
}

pub(crate) fn vault_preview_root(db_path: &Path) -> PathBuf {
    db_path.parent().unwrap_or_else(|| Path::new(".")).join("vault").join(".unlocked_preview")
}

pub(crate) fn sanitize_path_token(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || c == '-' || c == '_' { c } else { '_' })
        .take(48)
        .collect();
    let hash = &blake3::hash(raw.as_bytes()).to_hex()[..16];
    if cleaned.is_empty() { format!("t_{hash}") } else { format!("{cleaned}_{hash}") }
}

pub(crate) fn is_safe_rel_path(rel: &str) -> bool {
    let p = Path::new(rel);
    !rel.is_empty() && !rel.contains('\0') && !p.is_absolute()
        && p.components().next().is_some()
        && p.components().all(|c| matches!(c, Component::Normal(_)))
}

fn sanitize_ext(orig_rel: &str) -> String {
    let raw = Path::new(orig_rel).extension().and_then(|e| e.to_str()).unwrap_or("bin");
    let clean: String = raw.chars().filter(|c| c.is_ascii_alphanumeric()).take(10).collect();
    if clean.is_empty() { "bin".to_string() } else { clean }
}

fn ensure_private_dir(path: &Path) -> Result<()> {
    fs::create_dir_all(path)?;
    set_private_dir_mode(path);
    Ok(())
}

fn table_column_names(conn: &Connection, table: &str) -> Result<HashSet<String>> {
    let mut stmt = conn.prepare(&format!("PRAGMA table_info('{table}')"))?;
    let rows = stmt.query_map([], |r| r.get::<_, String>(1))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

pub(crate) fn ensure_vault_entry_columns(conn: &Connection) -> Result<()> {
    let cols = table_column_names(conn, "analysis_vault_entries")?;
    for col in ["aad_asset_id", "orig_thumb_rel_path"] {
        if !cols.contains(col) { conn.execute(&format!("ALTER TABLE analysis_vault_entries ADD COLUMN {col} TEXT"), [])?; }
    }
    Ok(())
}

pub(crate) fn has_recovery_config_columns(conn: &Connection) -> Result<bool> {
    let cols = table_column_names(conn, "analysis_vault_config")?;
    Ok(RECOVERY_CONFIG_COLS.iter().all(|(name, _)| cols.contains(*name)))
}

pub(crate) fn ensure_vault_config_columns(conn: &Connection) -> Result<()> {
    let cols = table_column_names(conn, "analysis_vault_config")?;
    for (name, ty) in RECOVERY_CONFIG_COLS {
        if !cols.contains(*name) { conn.execute(&format!("ALTER TABLE analysis_vault_config ADD COLUMN {name} {ty}"), [])?; }
    }
    Ok(())
}

fn recovery_status_from_conn(conn: &Connection, lib_id: &str) -> Result<RecoveryKeyStatus> {
    let mut st = RecoveryKeyStatus {
        library_id: lib_id.to_string(), configured: false, has_recovery_key: false,
        fingerprint: None, updated_at: None, key_version: None,
    };
    st.configured = conn
        .query_row("SELECT 1 FROM analysis_vault_config WHERE library_id = ?1", [lib_id], |r| r.get::<_, i64>(0))
        .optional()?.is_some();
    if !st.configured || !has_recovery_config_columns(conn)? { return Ok(st); }
    type RecMeta = (Option<String>, Option<Vec<u8>>, Option<i64>, Option<String>, Option<String>, Option<i64>, Option<i64>, Option<i64>);
    let Some((salt, blob, ver, fp, upd, m, t, par)): Option<RecMeta> = conn.query_row(
        "SELECT recovery_salt_hex, wrapped_key_recovery, recovery_key_version, recovery_key_fingerprint,
                recovery_key_updated_at, recovery_m_cost, recovery_t_cost, recovery_p_cost
         FROM analysis_vault_config WHERE library_id = ?1",
        [lib_id],
        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?)),
    ).optional()? else { st.configured = false; return Ok(st); };
    let active = salt.as_deref().is_some_and(|s| s.len() == 64)
        && blob.as_deref().is_some_and(|b| b.len() == 72)
        && ver.is_some_and(|v| v >= 1) && m.is_some() && t.is_some() && par.is_some();
    if active {
        st.has_recovery_key = true;
        st.fingerprint = fp;
        st.updated_at = upd;
        st.key_version = ver.and_then(|v| u32::try_from(v).ok());
    }
    Ok(st)
}

fn recovery_backoff_key(sess: &str) -> String { format!("{sess}::recovery") }
fn trimmed_lib_id(raw: &str) -> Result<&str> {
    let s = raw.trim();
    ensure!(!s.is_empty(), "INVALID_PARAMS");
    Ok(s)
}

impl Engine {
    pub(crate) fn vault_root_dir(&self) -> PathBuf {
        self.db_path.parent().unwrap_or_else(|| Path::new(".")).join("vault")
    }

    pub(crate) fn vault_preview_dir(&self, library_id: &str) -> PathBuf {
        vault_preview_root(&self.db_path).join(sanitize_path_token(library_id))
    }

    pub(crate) fn vault_sess_key(&self, library_id: &str) -> String {
        session_key(&self.db_path, library_id)
    }

    pub fn vault_status(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        purge_expired_sessions();
        let sess = self.vault_sess_key(lib_id);
        let (cfg, vaulted_count, rec) = self.with_read_conn(|conn| {
            ensure_library_conn(conn, lib_id)?;
            let cfg: Option<(i64, i64)> = conn
                .query_row(
                    "SELECT touch_id_enabled, auto_lock_secs FROM analysis_vault_config WHERE library_id = ?1",
                    [lib_id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            let vaulted_count: i64 = conn.query_row(
                "SELECT COUNT(*) FROM logical_assets WHERE origin_library_id = ?1 AND is_deleted = 0 AND vault_state = 'encrypted_vault'",
                [lib_id],
                |r| r.get(0),
            )?;
            let rec = recovery_status_from_conn(conn, lib_id)?;
            Ok((cfg, vaulted_count, rec))
        })?;
        let bio = biometric_type_name();
        Ok(json!({
            "library_id": lib_id,
            "configured": cfg.is_some(),
            "locked": !is_unlocked(&sess),
            "touch_id_supported": bio != "none",
            "biometry_type": bio,
            "touch_id_enabled": cfg.is_some_and(|(t, _)| t != 0),
            "auto_lock_secs": cfg.map(|(_, s)| s).unwrap_or(600),
            "vaulted_asset_count": vaulted_count,
            "has_recovery_key": rec.has_recovery_key,
            "recovery_key_fingerprint": rec.fingerprint,
            "recovery_key_updated_at": rec.updated_at,
            "recovery_key_version": rec.key_version,
        }))
    }

    pub fn has_recovery_key(&self, library_id: &str) -> Result<bool> {
        Ok(self.recovery_key_status(library_id)?.has_recovery_key)
    }

    pub fn recovery_key_status(&self, library_id: &str) -> Result<RecoveryKeyStatus> {
        let lib_id = trimmed_lib_id(library_id)?;
        let db = self.db_lock();
        ensure_library(&db, lib_id)?;
        recovery_status_from_conn(&db.conn, lib_id)
    }

    fn issue_recovery_key(&self, library_id: &str) -> Result<RecoveryKeyIssued> {
        let lib_id = trimmed_lib_id(library_id)?;
        let master = active_master_key(&self.vault_sess_key(lib_id))?;
        let prev_ver: Option<i64> = {
            let db = self.db_lock();
            ensure_library(&db, lib_id)?;
            ensure_vault_config_columns(&db.conn)?;
            db.conn
                .query_row("SELECT recovery_key_version FROM analysis_vault_config WHERE library_id = ?1", [lib_id], |r| r.get(0))
                .optional()?
                .ok_or_else(|| anyhow!("VAULT_LOCKED"))?
        };
        let rotated = prev_ver.is_some();
        let prev_u32 = prev_ver.and_then(|v| u32::try_from(v).ok()).unwrap_or(0);
        let key_version = prev_u32.checked_add(1).ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
        let (recovery_key, raw_key, fingerprint) = gen_recovery_material();
        let wrapped = wrap_master_key_with_recovery(&master, &raw_key, lib_id, key_version)?;
        let now = Database::now();
        let db = self.db_lock();
        let changed = db.conn.execute(
            "UPDATE analysis_vault_config
             SET recovery_salt_hex = ?1, wrapped_key_recovery = ?2, recovery_key_version = ?3,
                 recovery_key_fingerprint = ?4, recovery_key_updated_at = ?5,
                 recovery_m_cost = ?6, recovery_t_cost = ?7, recovery_p_cost = ?8, updated_at = ?5
             WHERE library_id = ?9 AND recovery_key_version IS ?10",
            params![
                wrapped.salt_hex, wrapped.blob, key_version as i64, fingerprint, now,
                wrapped.m_cost as i64, wrapped.t_cost as i64, wrapped.p_cost as i64, lib_id, prev_ver
            ],
        )?;
        ensure!(changed == 1, "MERGE_CONFLICT");
        Ok(RecoveryKeyIssued { library_id: lib_id.to_string(), recovery_key, fingerprint, updated_at: now, key_version, rotated })
    }

    pub fn generate_recovery_key(&self, library_id: &str) -> Result<RecoveryKeyIssued> { self.issue_recovery_key(library_id) }
    pub fn rotate_recovery_key(&self, library_id: &str) -> Result<RecoveryKeyIssued> { self.issue_recovery_key(library_id) }

    pub fn recover_passphrase_with_recovery_key(
        &self, library_id: &str, recovery_key: &str, new_passphrase: &str,
    ) -> Result<RecoveryResult> {
        let lib_id = trimmed_lib_id(library_id)?;
        ensure!(!recovery_key.trim().is_empty() && new_passphrase.len() >= 4, "INVALID_PARAMS");
        let sess = self.vault_sess_key(lib_id);
        let rec_sess = recovery_backoff_key(&sess);
        check_unlock_backoff(&rec_sess)?;
        let raw_key = parse_vault_recovery_key(recovery_key).map_err(|e| { record_unlock_failure(&rec_sess); e })?;
        let preview_dir = self.vault_preview_dir(lib_id);
        let (salt_hex, blob, key_ver, m_cost, t_cost, p_cost, ttl, pass_costs) = {
            let db = self.db_lock();
            ensure_library(&db, lib_id)?;
            if db.conn.query_row("SELECT 1 FROM analysis_vault_config WHERE library_id = ?1", [lib_id], |r| r.get::<_, i64>(0)).optional()?.is_none() {
                return Err(anyhow!("VAULT_LOCKED"));
            }
            if !has_recovery_config_columns(&db.conn)? { record_unlock_failure(&rec_sess); return Err(anyhow!("CRYPTO_AUTH_FAILED")); }
            type RecRow = (Option<String>, Option<Vec<u8>>, Option<i64>, Option<i64>, Option<i64>, Option<i64>, i64, i64, i64, i64, Option<Vec<u8>>);
            let row: RecRow = db.conn.query_row(
                "SELECT recovery_salt_hex, wrapped_key_recovery, recovery_key_version,
                        recovery_m_cost, recovery_t_cost, recovery_p_cost, auto_lock_secs,
                        m_cost, t_cost, p_cost, wrapped_key_bio
                 FROM analysis_vault_config WHERE library_id = ?1",
                [lib_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?, r.get(8)?, r.get(9)?, r.get(10)?)),
            )?;
            let (Some(s), Some(b), Some(v), Some(m), Some(t), Some(par), ttl, pm, pt, pp, w_bio) = row else {
                record_unlock_failure(&rec_sess); return Err(anyhow!("CRYPTO_AUTH_FAILED"));
            };
            let ver = u32::try_from(v).ok().filter(|&n| n >= 1).ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
            let (mc, tc, pc) = (
                u32::try_from(m).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?,
                u32::try_from(t).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?,
                u32::try_from(par).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?,
            );
            let pass_costs = if w_bio.is_some() {
                (
                    u32::try_from(pm).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?,
                    u32::try_from(pt).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?,
                    u32::try_from(pp).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?,
                )
            } else {
                (ARGON2_M_COST, ARGON2_T_COST, ARGON2_P_COST)
            };
            (s, b, ver, mc, tc, pc, ttl, pass_costs)
        };
        let master = unwrap_master_key_with_recovery(&blob, &raw_key, &salt_hex, lib_id, key_ver, m_cost, t_cost, p_cost)
            .map_err(|e| { record_unlock_failure(&rec_sess); e })?;
        let (new_salt, new_wrap) = wrap_master_key_with_costs(&master, new_passphrase, pass_costs.0, pass_costs.1, pass_costs.2)?;
        {
            let mut db = self.db_lock();
            let tx = db.tx()?;
            let updated = tx.execute(
                "UPDATE analysis_vault_config
                 SET m_cost = ?1, t_cost = ?2, p_cost = ?3, salt_hex = ?4, wrapped_key_pass = ?5, updated_at = ?6
                 WHERE library_id = ?7 AND recovery_key_version = ?8",
                params![pass_costs.0 as i64, pass_costs.1 as i64, pass_costs.2 as i64, new_salt, new_wrap, Database::now(), lib_id, key_ver as i64],
            )?;
            ensure!(updated == 1, "MERGE_CONFLICT");
            tx.commit()?;
        }
        clear_unlock_failure(&rec_sess);
        clear_unlock_failure(&sess);
        cache_unlocked_key(&sess, *master, ttl.max(30) as u64, preview_dir);
        Ok(RecoveryResult { library_id: lib_id.to_string(), recovered: true, locked: false, auto_lock_secs: ttl, key_version: key_ver })
    }

    pub fn vault_setup(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let passphrase = req_str(&p, "passphrase")?;
        let enable_touch_id = p.get("enable_touch_id").and_then(Value::as_bool).unwrap_or(false);
        let bio_secret = p.get("biometric_secret").and_then(Value::as_str);
        let auto_lock = p.get("auto_lock_secs").and_then(Value::as_u64);
        let sess = self.vault_sess_key(lib_id);
        let preview_dir = self.vault_preview_dir(lib_id);
        let db = self.db_lock();
        ensure_library(&db, lib_id)?;
        let master = setup_vault_config(&db.conn, lib_id, passphrase, enable_touch_id, bio_secret, auto_lock, &Database::now())?;
        cache_unlocked_key(&sess, *master, auto_lock.unwrap_or(600), preview_dir);
        Ok(json!({ "configured": true, "locked": false, "touch_id_enabled": enable_touch_id }))
    }

    pub fn vault_unlock(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let sess = self.vault_sess_key(lib_id);
        check_unlock_backoff(&sess)?;
        let preview_dir = self.vault_preview_dir(lib_id);
        let (m, t, par, salt, w_pass, bio_en, bio_salt, w_bio, ttl): (i64, i64, i64, String, Vec<u8>, i64, Option<String>, Option<Vec<u8>>, i64) = {
            let db = self.db_lock();
            ensure_library(&db, lib_id)?;
            db.conn.query_row(
                "SELECT m_cost, t_cost, p_cost, salt_hex, wrapped_key_pass, touch_id_enabled, bio_salt_hex, wrapped_key_bio, auto_lock_secs
                 FROM analysis_vault_config WHERE library_id = ?1",
                [lib_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?, r.get(8)?)),
            ).optional()?.ok_or_else(|| anyhow!("VAULT_LOCKED"))?
        };
        let (mc, tc, pc) = (
            u32::try_from(m).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?,
            u32::try_from(t).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?,
            u32::try_from(par).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?,
        );
        let master_res = if let Some(pass) = p.get("passphrase").and_then(Value::as_str).filter(|s| !s.is_empty()) {
            unwrap_master_key(&w_pass, pass, &salt, mc, tc, pc)
        } else if let Some(bio_sec) = p.get("biometric_secret").and_then(Value::as_str).filter(|s| !s.is_empty()) {
            let sys_ok = !p.get("use_system_biometric").and_then(Value::as_bool).unwrap_or(false)
                || verify_system_biometric("解锁 POTags 私密保险箱");
            if bio_en != 0 && sys_ok {
                bio_salt.zip(w_bio).ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))
                    .and_then(|(bs, wb)| unwrap_master_key(&wb, bio_sec, &bs, mc, tc, pc))
            } else { Err(anyhow!("CRYPTO_AUTH_FAILED")) }
        } else { return Err(anyhow!("INVALID_PARAMS")); };
        let master = master_res.inspect(|_| clear_unlock_failure(&sess)).inspect_err(|_| record_unlock_failure(&sess))?;
        cache_unlocked_key(&sess, *master, ttl.max(30) as u64, preview_dir);
        Ok(json!({ "locked": false, "auto_lock_secs": ttl }))
    }

    pub fn vault_lock(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        self.with_read_conn(|conn| ensure_library_conn(conn, lib_id))?;
        let preview_root = vault_preview_root(&self.db_path);
        let preview_dir = preview_root.join(sanitize_path_token(lib_id));
        let sess = self.vault_sess_key(lib_id);
        let was_unlocked = lock_session(&sess);
        purge_expired_sessions();
        if preview_dir.starts_with(&preview_root) && preview_dir != preview_root { let _ = fs::remove_dir_all(&preview_dir); }
        Ok(json!({ "locked": true, "was_unlocked": was_unlocked }))
    }

    pub fn vault_change_passphrase(&self, p: Value) -> Result<Value> {
        let (lib_id, old_pass, new_pass) = (req_str(&p, "library_id")?, req_str(&p, "old_passphrase")?, req_str(&p, "new_passphrase")?);
        ensure!(new_pass.len() >= 4, "INVALID_PARAMS");
        let sess = self.vault_sess_key(lib_id);
        check_unlock_backoff(&sess)?;
        let (mc, tc, pc, salt, w_pass, has_bio) = self.with_read_conn(|conn| {
            ensure_library_conn(conn, lib_id)?;
            let (m, t, par, salt, w_pass, w_bio): (i64, i64, i64, String, Vec<u8>, Option<Vec<u8>>) = conn.query_row(
                "SELECT m_cost, t_cost, p_cost, salt_hex, wrapped_key_pass, wrapped_key_bio
                 FROM analysis_vault_config WHERE library_id = ?1",
                [lib_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?)),
            ).optional()?.ok_or_else(|| anyhow!("VAULT_LOCKED"))?;
            Ok((
                u32::try_from(m).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?,
                u32::try_from(t).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?,
                u32::try_from(par).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?,
                salt, w_pass, w_bio.is_some(),
            ))
        })?;
        // 锁外执行 Argon2id 解包与重包裹，避免长时间占用数据库写锁
        let master = unwrap_master_key(&w_pass, old_pass, &salt, mc, tc, pc)
            .inspect(|_| clear_unlock_failure(&sess))
            .inspect_err(|_| record_unlock_failure(&sess))?;
        let (nm, nt, np) = if has_bio { (mc, tc, pc) } else { (ARGON2_M_COST, ARGON2_T_COST, ARGON2_P_COST) };
        let (new_salt, new_wrap) = wrap_master_key_with_costs(&master, new_pass, nm, nt, np)?;
        let db = self.db_lock();
        let updated = db.conn.execute(
            "UPDATE analysis_vault_config
             SET m_cost = ?1, t_cost = ?2, p_cost = ?3, salt_hex = ?4, wrapped_key_pass = ?5, updated_at = ?6
             WHERE library_id = ?7 AND salt_hex = ?8",
            params![nm as i64, nt as i64, np as i64, new_salt, new_wrap, Database::now(), lib_id, salt],
        )?;
        ensure!(updated == 1, "MERGE_CONFLICT");
        Ok(json!({ "updated": true }))
    }

    pub fn vault_list(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let _ = active_master_key(&self.vault_sess_key(lib_id))?;
        let limit = p.get("limit").and_then(Value::as_i64).unwrap_or(200).clamp(1, 1000);
        let items = self.with_read_conn(|conn| {
            ensure_library_conn(conn, lib_id)?;
            let sql = format!(
                "SELECT {ASSET_COLS} FROM logical_assets a {ASSET_JOIN}
                 WHERE a.is_deleted = 0 AND {LIBRARY_SCOPE} AND a.vault_state = 'encrypted_vault'
                 GROUP BY a.asset_id ORDER BY a.updated_at DESC LIMIT ?2"
            );
            collect_json(conn, &sql, params![lib_id, limit], asset_json_from_row)
        })?;
        Ok(json!({ "items": items, "total_count": items.len() }))
    }

    pub fn vault_preview(&self, p: Value) -> Result<Value> {
        let (lib_id, raw_id) = (req_str(&p, "library_id")?, req_str(&p, "asset_id")?);
        let master = active_master_key(&self.vault_sess_key(lib_id))?;
        let (vault_dir, preview_dir) = (self.vault_root_dir(), self.vault_preview_dir(lib_id));
        let (asset_id, file_id, orig_rel, vault_rel, aad_id): (String, String, String, String, String) = {
            let db = self.db_lock();
            ensure_library(&db, lib_id)?;
            ensure_vault_entry_columns(&db.conn)?;
            let aid = resolve_alias(&db.conn, raw_id)?;
            db.conn.query_row(
                "SELECT file_id, orig_rel_path, vault_rel_path, COALESCE(aad_asset_id, asset_id)
                 FROM analysis_vault_entries WHERE library_id = ?1 AND asset_id = ?2 LIMIT 1",
                params![lib_id, aid],
                |r| Ok((aid.clone(), r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
            ).optional()?.ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?
        };
        ensure!(is_safe_rel_path(&vault_rel), "INVALID_PARAMS");
        ensure_private_dir(&vault_dir)?;
        if let Some(preview_root) = preview_dir.parent() { ensure_private_dir(preview_root)?; }
        ensure_private_dir(&preview_dir)?;
        let out_path = preview_dir.join(format!("{}.{}", sanitize_path_token(&asset_id), sanitize_ext(&orig_rel)));
        let src_path = vault_dir.join(&vault_rel);
        if let Err(err) = decrypt_file_atomic(&master, &src_path, &out_path, &format!("file|{aad_id}|{file_id}|{orig_rel}")) {
            if aad_id != asset_id { decrypt_file_atomic(&master, &src_path, &out_path, &format!("file|{asset_id}|{file_id}|{orig_rel}"))?; }
            else { return Err(err); }
        }
        Ok(json!({ "asset_id": asset_id, "preview_path": out_path.to_string_lossy() }))
    }
}

pub(crate) fn req_str<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).ok_or_else(|| anyhow!("INVALID_PARAMS"))
}

pub(crate) fn req_str_array(v: &Value, key: &str) -> Result<Vec<String>> {
    let arr = v.get(key).and_then(Value::as_array).ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let out: Vec<String> = arr.iter().filter_map(Value::as_str).map(|s| s.trim().to_string()).filter(|s| !s.is_empty()).collect();
    ensure!(!out.is_empty(), "INVALID_PARAMS");
    Ok(out)
}
