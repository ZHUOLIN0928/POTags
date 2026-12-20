use crate::{
    db::Database,
    engine::{asset_json_from_row, Engine},
    query_ops::{collect_json, ensure_library, resolve_alias, ASSET_COLS, ASSET_JOIN, LIBRARY_SCOPE},
    vault_crypto::{
        active_master_key, biometric_type_name, cache_unlocked_key, decrypt_file_atomic,
        is_unlocked, lock_session, session_key, set_private_dir_mode, setup_vault_config,
        unwrap_master_key, verify_system_biometric, wrap_master_key,
    },
};
use anyhow::{anyhow, ensure, Result};
use rusqlite::{params, Connection, OptionalExtension};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    fs,
    path::{Component, Path, PathBuf},
    sync::{Mutex, OnceLock},
    time::{Duration, Instant},
};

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
    db_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join("vault")
        .join(".unlocked_preview")
}

pub(crate) fn sanitize_path_token(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .take(48)
        .collect();
    let hash = &blake3::hash(raw.as_bytes()).to_hex()[..16];
    if cleaned.is_empty() {
        format!("t_{hash}")
    } else {
        format!("{cleaned}_{hash}")
    }
}

pub(crate) fn is_safe_rel_path(rel: &str) -> bool {
    let p = Path::new(rel);
    !rel.is_empty()
        && !rel.contains('\0')
        && !p.is_absolute()
        && p.components().next().is_some()
        && p.components().all(|c| matches!(c, Component::Normal(_)))
}

fn sanitize_ext(orig_rel: &str) -> String {
    let raw = Path::new(orig_rel).extension().and_then(|e| e.to_str()).unwrap_or("bin");
    let clean: String = raw.chars().filter(|c| c.is_ascii_alphanumeric()).take(10).collect();
    if clean.is_empty() { "bin".to_string() } else { clean }
}

pub(crate) fn ensure_vault_entry_columns(conn: &Connection) -> Result<()> {
    let (mut has_aad, mut has_thumb) = (false, false);
    let mut stmt = conn.prepare("PRAGMA table_info('analysis_vault_entries')")?;
    let mut rows = stmt.query([])?;
    while let Some(r) = rows.next()? {
        let name: String = r.get(1)?;
        if name == "aad_asset_id" {
            has_aad = true;
        } else if name == "orig_thumb_rel_path" {
            has_thumb = true;
        }
    }
    drop(rows);
    drop(stmt);
    if !has_aad {
        conn.execute("ALTER TABLE analysis_vault_entries ADD COLUMN aad_asset_id TEXT", [])?;
    }
    if !has_thumb {
        conn.execute("ALTER TABLE analysis_vault_entries ADD COLUMN orig_thumb_rel_path TEXT", [])?;
    }
    Ok(())
}

impl Engine {
    pub(crate) fn vault_root_dir(&self) -> PathBuf {
        let db = self.db_lock();
        db.path.parent().unwrap_or_else(|| Path::new(".")).join("vault")
    }

    pub(crate) fn vault_preview_dir(&self, library_id: &str) -> PathBuf {
        let db = self.db_lock();
        vault_preview_root(&db.path).join(sanitize_path_token(library_id))
    }

    pub(crate) fn vault_sess_key(&self, library_id: &str) -> String {
        let db = self.db_lock();
        session_key(&db.path, library_id)
    }

    pub fn vault_status(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let sess = self.vault_sess_key(lib_id);
        let db = self.db_lock();
        ensure_library(&db, lib_id)?;
        let cfg: Option<(i64, i64)> = db
            .conn
            .query_row(
                "SELECT touch_id_enabled, auto_lock_secs FROM analysis_vault_config WHERE library_id = ?1",
                [lib_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        let vaulted_count: i64 = db.conn.query_row(
            "SELECT COUNT(*) FROM logical_assets WHERE origin_library_id = ?1 AND is_deleted = 0 AND vault_state = 'encrypted_vault'",
            [lib_id],
            |r| r.get(0),
        )?;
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
        }))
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
        cache_unlocked_key(&sess, master, auto_lock.unwrap_or(600), preview_dir);
        Ok(json!({ "configured": true, "locked": false, "touch_id_enabled": enable_touch_id }))
    }

    pub fn vault_unlock(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let sess = self.vault_sess_key(lib_id);
        check_unlock_backoff(&sess)?;
        let preview_dir = self.vault_preview_dir(lib_id);
        let row: (i64, i64, i64, String, Vec<u8>, i64, Option<String>, Option<Vec<u8>>, i64) = {
            let db = self.db_lock();
            ensure_library(&db, lib_id)?;
            db.conn
                .query_row(
                    "SELECT m_cost, t_cost, p_cost, salt_hex, wrapped_key_pass,
                            touch_id_enabled, bio_salt_hex, wrapped_key_bio, auto_lock_secs
                     FROM analysis_vault_config WHERE library_id = ?1",
                    [lib_id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?, r.get(8)?)),
                )
                .optional()?
                .ok_or_else(|| anyhow!("VAULT_LOCKED"))?
        };
        let (m, t, par, salt, w_pass, bio_en, bio_salt, w_bio, ttl) = row;
        let master_res = if let Some(pass) = p.get("passphrase").and_then(Value::as_str).filter(|s| !s.is_empty()) {
            unwrap_master_key(&w_pass, pass, &salt, m as u32, t as u32, par as u32)
        } else if let Some(bio_sec) = p.get("biometric_secret").and_then(Value::as_str).filter(|s| !s.is_empty()) {
            if bio_en == 0 {
                Err(anyhow!("CRYPTO_AUTH_FAILED"))
            } else if p.get("use_system_biometric").and_then(Value::as_bool).unwrap_or(false)
                && !verify_system_biometric("解锁 POTags 私密保险箱")
            {
                Err(anyhow!("CRYPTO_AUTH_FAILED"))
            } else if let Some((bs, wb)) = bio_salt.zip(w_bio) {
                unwrap_master_key(&wb, bio_sec, &bs, m as u32, t as u32, par as u32)
            } else {
                Err(anyhow!("CRYPTO_AUTH_FAILED"))
            }
        } else {
            return Err(anyhow!("INVALID_PARAMS"));
        };
        let master = match master_res {
            Ok(key) => {
                clear_unlock_failure(&sess);
                key
            }
            Err(err) => {
                record_unlock_failure(&sess);
                return Err(err);
            }
        };
        cache_unlocked_key(&sess, master, ttl.max(30) as u64, preview_dir);
        Ok(json!({ "locked": false, "auto_lock_secs": ttl }))
    }

    pub fn vault_lock(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let (sess, preview_root, preview_dir) = {
            let db = self.db_lock();
            ensure_library(&db, lib_id)?;
            let root = vault_preview_root(&db.path);
            let dir = root.join(sanitize_path_token(lib_id));
            (session_key(&db.path, lib_id), root, dir)
        };
        let was_unlocked = lock_session(&sess);
        if preview_dir.starts_with(&preview_root) && preview_dir != preview_root {
            let _ = fs::remove_dir_all(&preview_dir);
        }
        Ok(json!({ "locked": true, "was_unlocked": was_unlocked }))
    }

    pub fn vault_change_passphrase(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let old_pass = req_str(&p, "old_passphrase")?;
        let new_pass = req_str(&p, "new_passphrase")?;
        ensure!(new_pass.len() >= 4, "INVALID_PARAMS");
        let db = self.db_lock();
        ensure_library(&db, lib_id)?;
        let (m, t, par, salt, w_pass): (i64, i64, i64, String, Vec<u8>) = db
            .conn
            .query_row(
                "SELECT m_cost, t_cost, p_cost, salt_hex, wrapped_key_pass FROM analysis_vault_config WHERE library_id = ?1",
                [lib_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .optional()?
            .ok_or_else(|| anyhow!("VAULT_LOCKED"))?;
        let master = unwrap_master_key(&w_pass, old_pass, &salt, m as u32, t as u32, par as u32)?;
        let (new_salt, new_wrap) = wrap_master_key(&master, new_pass)?;
        db.conn.execute(
            "UPDATE analysis_vault_config SET salt_hex = ?1, wrapped_key_pass = ?2, updated_at = ?3 WHERE library_id = ?4",
            params![new_salt, new_wrap, Database::now(), lib_id],
        )?;
        Ok(json!({ "updated": true }))
    }

    pub fn vault_list(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let _ = active_master_key(&self.vault_sess_key(lib_id))?;
        let limit = p.get("limit").and_then(Value::as_i64).unwrap_or(200).clamp(1, 1000);
        let db = self.db_lock();
        ensure_library(&db, lib_id)?;
        let sql = format!(
            "SELECT {ASSET_COLS} FROM logical_assets a {ASSET_JOIN}
             WHERE a.is_deleted = 0 AND {LIBRARY_SCOPE} AND a.vault_state = 'encrypted_vault'
             GROUP BY a.asset_id ORDER BY a.updated_at DESC LIMIT ?2"
        );
        let items = collect_json(&db.conn, &sql, params![lib_id, limit], asset_json_from_row)?;
        Ok(json!({ "items": items, "total_count": items.len() }))
    }

    pub fn vault_preview(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let raw_id = req_str(&p, "asset_id")?;
        let master = active_master_key(&self.vault_sess_key(lib_id))?;
        let vault_dir = self.vault_root_dir();
        let preview_dir = self.vault_preview_dir(lib_id);
        let (asset_id, file_id, orig_rel, vault_rel, aad_id): (String, String, String, String, String) = {
            let db = self.db_lock();
            ensure_library(&db, lib_id)?;
            ensure_vault_entry_columns(&db.conn)?;
            let aid = resolve_alias(&db.conn, raw_id)?;
            db.conn
                .query_row(
                    "SELECT file_id, orig_rel_path, vault_rel_path, COALESCE(aad_asset_id, asset_id)
                     FROM analysis_vault_entries
                     WHERE library_id = ?1 AND asset_id = ?2 LIMIT 1",
                    params![lib_id, aid],
                    |r| Ok((aid.clone(), r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?)),
                )
                .optional()?
                .ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?
        };
        ensure!(is_safe_rel_path(&vault_rel), "INVALID_PARAMS");
        fs::create_dir_all(&vault_dir)?;
        set_private_dir_mode(&vault_dir);
        if let Some(preview_root) = preview_dir.parent() {
            fs::create_dir_all(preview_root)?;
            set_private_dir_mode(preview_root);
        }
        fs::create_dir_all(&preview_dir)?;
        set_private_dir_mode(&preview_dir);
        let ext = sanitize_ext(&orig_rel);
        let out_path = preview_dir.join(format!("{}.{ext}", sanitize_path_token(&asset_id)));
        let aad = format!("file|{aad_id}|{file_id}|{orig_rel}");
        let src_path = vault_dir.join(&vault_rel);
        if let Err(err) = decrypt_file_atomic(&master, &src_path, &out_path, &aad) {
            if aad_id != asset_id {
                let fallback_aad = format!("file|{asset_id}|{file_id}|{orig_rel}");
                decrypt_file_atomic(&master, &src_path, &out_path, &fallback_aad)?;
            } else {
                return Err(err);
            }
        }
        Ok(json!({ "asset_id": asset_id, "preview_path": out_path.to_string_lossy() }))
    }
}

pub(crate) fn req_str<'a>(v: &'a Value, key: &str) -> Result<&'a str> {
    v.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("INVALID_PARAMS"))
}

pub(crate) fn req_str_array(v: &Value, key: &str) -> Result<Vec<String>> {
    let arr = v.get(key).and_then(Value::as_array).ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let out: Vec<String> = arr
        .iter()
        .filter_map(Value::as_str)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    ensure!(!out.is_empty(), "INVALID_PARAMS");
    Ok(out)
}
