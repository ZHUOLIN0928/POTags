use crate::{
    db::Database,
    engine::{uuid, Engine},
    query_ops::{ensure_library, resolve_alias},
    semantic_tags::rebuild_asset_tags_fts,
    vault_crypto::{active_master_key, decrypt_file_atomic, encrypt_file_atomic},
    vault_ops::{req_str, req_str_array},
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
        let db_base = { self.db.lock().unwrap().path.parent().unwrap_or_else(|| Path::new(".")).to_path_buf() };
        let mut moved = 0usize;

        for raw_id in raw_ids {
            let (asset_id, thumb_rel, files): (String, Option<String>, Vec<(String, String, String, String, i64)>) = {
                let db = self.db.lock().unwrap();
                ensure_library(&db, lib_id)?;
                let aid = resolve_alias(&db.conn, &raw_id)?;
                let (state, thumb): (String, Option<String>) = db
                    .conn
                    .query_row(
                        "SELECT vault_state, thumb_rel_path FROM logical_assets WHERE asset_id = ?1 AND is_deleted = 0",
                        [&aid],
                        |r| Ok((r.get(0)?, r.get(1)?)),
                    )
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

            let mut encrypted_records: Vec<(String, String, String, u64, String, Option<String>, PathBuf)> = Vec::new();
            let mut thumb_vault_rel: Option<String> = None;
            let mut plain_thumb_path: Option<PathBuf> = None;
            if let Some(ref tr) = thumb_rel {
                let src_thumb = db_base.join(tr);
                if src_thumb.is_file() {
                    let rel = format!("thumbs/{asset_id}.pthumb");
                    let aad = format!("thumb|{asset_id}|{tr}");
                    encrypt_file_atomic(&master, &src_thumb, &vault_dir.join(&rel), &aad)?;
                    thumb_vault_rel = Some(rel);
                    plain_thumb_path = Some(src_thumb);
                }
            }

            for (file_id, root_id, root_abs, rel_path, is_online) in files {
                ensure!(is_online != 0, "ROOT_OFFLINE");
                let src = Path::new(&root_abs).join(&rel_path);
                ensure!(src.is_file(), "ROOT_OFFLINE");
                let vault_rel = format!("files/{file_id}.pvault");
                let aad = format!("file|{asset_id}|{file_id}|{rel_path}");
                let bytes = encrypt_file_atomic(&master, &src, &vault_dir.join(&vault_rel), &aad)?;
                encrypted_records.push((file_id, root_id, rel_path, bytes, vault_rel, thumb_vault_rel.clone(), src));
            }

            {
                let mut db = self.db.lock().unwrap();
                let tx = db.tx()?;
                let now = Database::now();
                for (file_id, root_id, rel_path, bytes, vault_rel, tv_rel, _) in &encrypted_records {
                    tx.execute(
                        "INSERT OR REPLACE INTO analysis_vault_entries(
                            entry_id, library_id, asset_id, file_id, watch_root_id,
                            orig_rel_path, orig_byte_size, vault_rel_path, thumb_vault_rel_path, moved_in_at
                         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
                        params![
                            format!("ve-{}", uuid()), lib_id, asset_id, file_id, root_id,
                            rel_path, *bytes as i64, vault_rel, tv_rel, now
                        ],
                    )?;
                }
                tx.execute(
                    "UPDATE logical_assets SET vault_state = 'encrypted_vault', thumb_rel_path = NULL, updated_at = ?1
                     WHERE asset_id = ?2",
                    params![now, asset_id],
                )?;
                tx.execute("DELETE FROM fts_asset_search WHERE asset_id = ?1", [&asset_id])?;
                tx.commit()?;
            }

            for (_, _, _, _, _, _, src_path) in encrypted_records {
                let _ = fs::remove_file(src_path);
            }
            if let Some(pt) = plain_thumb_path {
                let _ = fs::remove_file(pt);
            }
            moved += 1;
        }
        Ok(json!({ "moved_in": moved }))
    }

    /// 无损移出私密保险箱：AEAD 校验解密 -> 原子还原回原始路径（防撞名）-> 清理密文 -> 恢复主墙与 FTS5 检索。
    pub fn vault_move_out(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let raw_ids = req_str_array(&p, "asset_ids")?;
        let master = active_master_key(&self.vault_sess_key(lib_id))?;
        let vault_dir = self.vault_root_dir();
        let mut restored = 0usize;

        for raw_id in raw_ids {
            let (asset_id, entries): (String, Vec<(String, String, String, String, String, Option<String>, i64)>) = {
                let db = self.db.lock().unwrap();
                ensure_library(&db, lib_id)?;
                let aid = resolve_alias(&db.conn, &raw_id)?;
                let mut stmt = db.conn.prepare(
                    "SELECT e.file_id, r.abs_path, e.orig_rel_path, e.vault_rel_path, e.entry_id, e.thumb_vault_rel_path, r.is_online
                     FROM analysis_vault_entries e JOIN watch_roots r ON r.root_id = e.watch_root_id
                     WHERE e.library_id = ?1 AND e.asset_id = ?2",
                )?;
                let rows = stmt
                    .query_map(params![lib_id, aid], |r| {
                        Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?, r.get(6)?))
                    })?
                    .collect::<rusqlite::Result<Vec<_>>>()?;
                (aid, rows)
            };
            if entries.is_empty() {
                continue;
            }
            let mut cleanup_paths = Vec::new();
            let mut rel_updates: Vec<(String, String)> = Vec::new();
            for (file_id, root_abs, orig_rel, vault_rel, _, thumb_vrel, is_online) in &entries {
                ensure!(*is_online != 0 && Path::new(root_abs).is_dir(), "ROOT_OFFLINE");
                let dst = unique_restore_path(Path::new(root_abs), orig_rel);
                let aad = format!("file|{asset_id}|{file_id}|{orig_rel}");
                let src_vault = vault_dir.join(vault_rel);
                decrypt_file_atomic(&master, &src_vault, &dst, &aad)?;
                let final_rel = dst.strip_prefix(root_abs).unwrap_or(&dst).to_string_lossy().to_string();
                if final_rel != *orig_rel {
                    rel_updates.push((file_id.clone(), final_rel));
                }
                cleanup_paths.push(src_vault);
                if let Some(tv) = thumb_vrel {
                    let thumb_src = vault_dir.join(tv);
                    if thumb_src.is_file() {
                        let thumb_rel: Option<String> = {
                            let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
                            db.conn
                                .query_row(
                                    "SELECT thumb_rel_path FROM logical_assets WHERE asset_id = ?1",
                                    [&asset_id],
                                    |r| r.get::<_, Option<String>>(0),
                                )
                                .ok()
                                .flatten()
                        };
                        if let Some(rel) = thumb_rel.filter(|s| !s.is_empty()) {
                            let db_path = self.db_path();
                            let base = db_path.parent().unwrap_or_else(|| Path::new("."));
                            let thumb_dst = base.join(&rel);
                            let _ = decrypt_file_atomic(&master, &thumb_src, &thumb_dst, &format!("thumb|{asset_id}"));
                        }
                    }
                    cleanup_paths.push(thumb_src);
                }
            }
            {
                let mut db = self.db.lock().unwrap();
                let tx = db.tx()?;
                let now = Database::now();
                for (file_id, new_rel) in rel_updates {
                    tx.execute("UPDATE file_instances SET rel_path = ?1 WHERE file_id = ?2", params![new_rel, file_id])?;
                }
                tx.execute(
                    "UPDATE logical_assets SET vault_state = 'none', updated_at = ?1 WHERE asset_id = ?2",
                    params![now, asset_id],
                )?;
                tx.execute("DELETE FROM analysis_vault_entries WHERE library_id = ?1 AND asset_id = ?2", params![lib_id, asset_id])?;
                rebuild_asset_tags_fts(&tx, &asset_id)?;
                if let Ok(ocr) = tx.query_row(
                    "SELECT text_summary FROM asset_signals WHERE asset_id = ?1 AND signal_type = 'ocr_text' AND text_summary IS NOT NULL LIMIT 1",
                    [&asset_id],
                    |r| r.get::<_, String>(0),
                ) {
                    tx.execute(
                        "UPDATE fts_asset_search SET ocr_text = ?1 WHERE asset_id = ?2",
                        params![crate::text_index::tokenize(&ocr), asset_id],
                    )?;
                }
                tx.commit()?;
            }
            for p in cleanup_paths {
                let _ = fs::remove_file(p);
            }
            restored += 1;
        }
        Ok(json!({ "moved_out": restored }))
    }
}

fn unique_restore_path(root: &Path, orig_rel: &str) -> PathBuf {
    let first = root.join(orig_rel);
    if !first.exists() {
        return first;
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
            return cand;
        }
    }
    first
}
