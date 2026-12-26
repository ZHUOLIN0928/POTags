use crate::{
    db::Database,
    engine::{uuid, Engine},
    query_ops::{ensure_library, resolve_alias, LIBRARY_SCOPE},
    semantic_tags::rebuild_asset_tags_fts,
    vault_crypto::{active_master_key, decrypt_file_atomic_mode, encrypt_file_atomic, set_private_dir_mode},
    vault_ops::{ensure_vault_entry_columns, is_safe_rel_path, req_str, req_str_array},
};
use anyhow::{anyhow, ensure, Result};
use rusqlite::{params, OptionalExtension};
use serde_json::{json, Value};
use std::{
    fs,
    path::{Path, PathBuf},
};

impl Engine {
    /// 移入私密保险箱：AEAD 原子加密原件与缩略图 -> 二次校验完整 -> 安全移除原路径明文 -> 彻底屏蔽主墙/搜索/MCP。
    pub fn vault_move_in(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let raw_ids = req_str_array(&p, "asset_ids")?;
        let master = active_master_key(&self.vault_sess_key(lib_id))?;
        let vault_dir = self.vault_root_dir();
        let db_base = self.db_path.parent().unwrap_or_else(|| Path::new(".")).to_path_buf();
        fs::create_dir_all(&vault_dir)?;
        set_private_dir_mode(&vault_dir);
        let mut moved = 0usize;

        for raw_id in raw_ids {
            let (asset_id, thumb_rel, files): (String, Option<String>, Vec<(String, String, String, String, i64)>) = {
                let db = self.db_lock();
                ensure_library(&db, lib_id)?;
                ensure_vault_entry_columns(&db.conn)?;
                let aid = resolve_alias(&db.conn, &raw_id)?;
                let sql = format!(
                    "SELECT a.vault_state, a.thumb_rel_path FROM logical_assets a
                     WHERE a.asset_id = ?2 AND a.is_deleted = 0 AND {LIBRARY_SCOPE}"
                );
                let (state, thumb): (String, Option<String>) = db
                    .conn
                    .query_row(&sql, params![lib_id, aid], |r| Ok((r.get(0)?, r.get(1)?)))
                    .optional()?
                    .ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?;
                if state == "encrypted_vault" {
                    continue;
                }
                let mut stmt = db.conn.prepare(
                    "SELECT f.file_id, f.watch_root_id, r.abs_path, f.rel_path, r.is_online
                     FROM file_instances f JOIN watch_roots r ON r.root_id = f.watch_root_id
                     WHERE f.asset_id = ?1",
                )?;
                let rows = stmt
                    .query_map([&aid], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)))?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                (aid, thumb, rows)
            };

            let mut encrypted_records: Vec<(String, String, String, u64, String, Option<String>, Option<String>, PathBuf)> = Vec::new();
            let mut thumb_vault_rel: Option<String> = None;
            let mut orig_thumb_rel: Option<String> = None;
            let mut plain_thumb_path: Option<PathBuf> = None;
            if let Some(ref tr) = thumb_rel {
                ensure!(is_safe_rel_path(tr), "INVALID_PARAMS");
                let src_thumb = db_base.join(tr);
                if ensure_regular_non_symlink(&src_thumb)? {
                    let rel = format!("thumbs/{asset_id}.pthumb");
                    let aad = format!("thumb|{asset_id}|{tr}");
                    encrypt_file_atomic(&master, &src_thumb, &vault_dir.join(&rel), &aad)?;
                    thumb_vault_rel = Some(rel);
                    orig_thumb_rel = Some(tr.clone());
                    plain_thumb_path = Some(src_thumb);
                }
            }

            for (file_id, root_id, root_abs, rel_path, is_online) in files {
                ensure!(is_online != 0, "ROOT_OFFLINE");
                ensure!(is_safe_rel_path(&rel_path), "INVALID_PARAMS");
                let src = Path::new(&root_abs).join(&rel_path);
                ensure!(ensure_regular_non_symlink(&src)?, "ROOT_OFFLINE");
                let vault_rel = format!("files/{file_id}.pvault");
                let aad = format!("file|{asset_id}|{file_id}|{rel_path}");
                let bytes = encrypt_file_atomic(&master, &src, &vault_dir.join(&vault_rel), &aad)?;
                encrypted_records.push((
                    file_id, root_id, rel_path, bytes, vault_rel,
                    thumb_vault_rel.clone(), orig_thumb_rel.clone(), src,
                ));
            }

            {
                let mut db = self.db_lock();
                ensure_vault_entry_columns(&db.conn)?;
                let tx = db.tx()?;
                let now = Database::now();
                for (file_id, root_id, rel_path, bytes, vault_rel, tv_rel, otr_rel, _) in &encrypted_records {
                    tx.execute(
                        "INSERT OR REPLACE INTO analysis_vault_entries(
                            entry_id, library_id, asset_id, file_id, watch_root_id,
                            orig_rel_path, orig_byte_size, vault_rel_path, thumb_vault_rel_path,
                            aad_asset_id, orig_thumb_rel_path, moved_in_at
                         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)",
                        params![
                            format!("ve-{}", uuid()), lib_id, asset_id, file_id, root_id,
                            rel_path, *bytes as i64, vault_rel, tv_rel, asset_id, otr_rel, now
                        ],
                    )?;
                }
                tx.execute(
                    "UPDATE logical_assets SET vault_state = 'encrypted_vault', thumb_rel_path = NULL, updated_at = ?1
                     WHERE asset_id = ?2",
                    params![now, asset_id],
                )?;
                crate::db::fts_delete_asset(&tx, &asset_id)?;
                tx.commit()?;
            }

            for (_, _, _, _, _, _, _, src_path) in encrypted_records {
                if let Err(err) = fs::remove_file(&src_path) {
                    eprintln!("[vault] warning: failed to remove plaintext file {}: {err}", src_path.display());
                }
            }
            if let Some(pt) = plain_thumb_path {
                if let Err(err) = fs::remove_file(&pt) {
                    eprintln!("[vault] warning: failed to remove plaintext thumb {}: {err}", pt.display());
                }
            }
            moved += 1;
        }
        if moved > 0 {
            crate::siglip2_vectors::clear_vector_cache();
        }
        Ok(json!({ "moved_in": moved }))
    }

    /// 无损移出私密保险箱：AEAD 校验解密 -> 原子还原回原始路径（防撞名）-> 清理密文 -> 恢复主墙与 FTS5 检索。
    pub fn vault_move_out(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let raw_ids = req_str_array(&p, "asset_ids")?;
        let master = active_master_key(&self.vault_sess_key(lib_id))?;
        let vault_dir = self.vault_root_dir();
        let db_base = self.db_path.parent().unwrap_or_else(|| Path::new(".")).to_path_buf();
        let mut restored = 0usize;

        for raw_id in raw_ids {
            type VaultRow = (String, String, String, String, String, Option<String>, i64, String, Option<String>);
            let (asset_id, entries): (String, Vec<VaultRow>) = {
                let db = self.db_lock();
                ensure_library(&db, lib_id)?;
                ensure_vault_entry_columns(&db.conn)?;
                let aid = resolve_alias(&db.conn, &raw_id)?;
                let mut stmt = db.conn.prepare(
                    "SELECT e.file_id, r.abs_path, e.orig_rel_path, e.vault_rel_path, e.entry_id,
                            e.thumb_vault_rel_path, r.is_online, COALESCE(e.aad_asset_id, e.asset_id),
                            e.orig_thumb_rel_path
                     FROM analysis_vault_entries e JOIN watch_roots r ON r.root_id = e.watch_root_id
                     WHERE e.library_id = ?1 AND e.asset_id = ?2",
                )?;
                let rows = stmt
                    .query_map(params![lib_id, aid], |r| {
                        Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?, r.get(7)?, r.get(8)?))
                    })?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                (aid, rows)
            };
            if entries.is_empty() {
                continue;
            }
            let mut cleanup_paths = Vec::new();
            let mut written_paths: Vec<PathBuf> = Vec::new();
            let mut rel_updates: Vec<(String, String)> = Vec::new();
            let mut restored_thumb_rel: Option<String> = None;
            let mut thumb_attempted = false;
            let restore_res: Result<()> = (|| {
                for (file_id, root_abs, orig_rel, vault_rel, _, thumb_vrel, is_online, aad_id, orig_thumb_rel) in &entries {
                    ensure!(*is_online != 0 && Path::new(root_abs).is_dir(), "ROOT_OFFLINE");
                    ensure!(is_safe_rel_path(orig_rel) && is_safe_rel_path(vault_rel), "INVALID_PARAMS");
                    let dst = unique_restore_path(Path::new(root_abs), orig_rel)?;
                    let aad = format!("file|{aad_id}|{file_id}|{orig_rel}");
                    let src_vault = vault_dir.join(vault_rel);
                    if let Err(err) = decrypt_file_atomic_mode(&master, &src_vault, &dst, &aad, false) {
                        if *aad_id != asset_id {
                            let fallback_aad = format!("file|{asset_id}|{file_id}|{orig_rel}");
                            decrypt_file_atomic_mode(&master, &src_vault, &dst, &fallback_aad, false)?;
                        } else {
                            return Err(err);
                        }
                    }
                    written_paths.push(dst.clone());
                    let final_rel = dst.strip_prefix(root_abs).unwrap_or(&dst).to_string_lossy().to_string();
                    if final_rel != *orig_rel {
                        rel_updates.push((file_id.clone(), final_rel));
                    }
                    cleanup_paths.push(src_vault);
                    if !thumb_attempted {
                        if let (Some(tv), Some(tr)) = (thumb_vrel, orig_thumb_rel) {
                            thumb_attempted = true;
                            let thumb_src = vault_dir.join(tv);
                            if is_safe_rel_path(tv) && is_safe_rel_path(tr) && thumb_src.is_file() {
                                let thumb_dst = db_base.join(tr);
                                let t_aad = format!("thumb|{aad_id}|{tr}");
                                let t_res = decrypt_file_atomic_mode(&master, &thumb_src, &thumb_dst, &t_aad, false).or_else(|e| {
                                    if *aad_id != asset_id {
                                        decrypt_file_atomic_mode(&master, &thumb_src, &thumb_dst, &format!("thumb|{asset_id}|{tr}"), false)
                                    } else {
                                        Err(e)
                                    }
                                });
                                match t_res {
                                    Ok(_) => {
                                        written_paths.push(thumb_dst);
                                        restored_thumb_rel = Some(tr.clone());
                                        cleanup_paths.push(thumb_src);
                                    }
                                    Err(err) => {
                                        eprintln!("[vault] warning: failed to restore thumb {tr} for {asset_id}: {err}");
                                    }
                                }
                            }
                        }
                    }
                }
                let mut db = self.db_lock();
                let tx = db.tx()?;
                let now = Database::now();
                for (file_id, new_rel) in rel_updates {
                    tx.execute("UPDATE file_instances SET rel_path = ?1 WHERE file_id = ?2", params![new_rel, file_id])?;
                }
                tx.execute(
                    "UPDATE logical_assets
                     SET vault_state = 'none', thumb_rel_path = COALESCE(?1, thumb_rel_path), updated_at = ?2
                     WHERE asset_id = ?3",
                    params![restored_thumb_rel, now, asset_id],
                )?;
                tx.execute("DELETE FROM analysis_vault_entries WHERE library_id = ?1 AND asset_id = ?2", params![lib_id, asset_id])?;
                rebuild_asset_tags_fts(&tx, &asset_id)?;
                if let Ok(ocr) = tx.query_row(
                    "SELECT text_summary FROM asset_signals WHERE asset_id = ?1 AND signal_type = 'ocr_text' AND text_summary IS NOT NULL LIMIT 1",
                    [&asset_id],
                    |r| r.get::<_, String>(0),
                ) {
                    crate::db::fts_update_column(&tx, &asset_id, "ocr_text", &crate::text_index::tokenize(&ocr))?;
                }
                tx.commit()?;
                Ok(())
            })();
            if let Err(err) = restore_res {
                for wp in written_paths {
                    let _ = fs::remove_file(&wp);
                }
                return Err(err);
            }
            for p in cleanup_paths {
                if let Err(err) = fs::remove_file(&p) {
                    eprintln!("[vault] warning: failed to remove vault file {}: {err}", p.display());
                }
            }
            restored += 1;
        }
        if restored > 0 {
            crate::siglip2_vectors::clear_vector_cache();
        }
        Ok(json!({ "moved_out": restored }))
    }
}

fn ensure_regular_non_symlink(path: &Path) -> Result<bool> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            ensure!(!meta.file_type().is_symlink(), "INVALID_PARAMS");
            Ok(meta.file_type().is_file())
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(e) => Err(e.into()),
    }
}

fn unique_restore_path(root: &Path, orig_rel: &str) -> Result<PathBuf> {
    let first = root.join(orig_rel);
    if !first.exists() {
        return Ok(first);
    }
    let rel = Path::new(orig_rel);
    let stem = rel.file_stem().and_then(|s| s.to_str()).unwrap_or("restored");
    let ext = rel.extension().and_then(|s| s.to_str());
    let parent = rel.parent().unwrap_or_else(|| Path::new(""));
    for idx in 1..1000 {
        let name = match ext {
            Some(e) => format!("{stem}_restored_{idx}.{e}"),
            None => format!("{stem}_restored_{idx}"),
        };
        let cand = root.join(parent).join(name);
        if !cand.exists() {
            return Ok(cand);
        }
    }
    Err(anyhow!("MERGE_CONFLICT"))
}
