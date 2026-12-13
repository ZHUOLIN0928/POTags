use crate::{
    db::Database,
    engine::{uuid, Engine},
    query_ops::ensure_library,
    scanner,
    vault_ops::req_str,
};
use anyhow::{anyhow, ensure, Result};
use rusqlite::{params, OptionalExtension};
use serde_json::{json, Value};
use std::{collections::HashMap, path::Path};

impl Engine {
    /// 列出当前 `.sqlite` 数据库文件内包含的全部资源库及默认主库 ID（支撑 Obsidian 式多库切换与打开已有库目录）。
    pub fn library_list(&self) -> Result<Value> {
        let db = self.db.lock().unwrap();
        let db_path = db.path.to_string_lossy().to_string();
        let mut stmt = db.conn.prepare(
            "SELECT l.library_id, l.name, l.is_primary, l.merge_state, l.created_at, l.updated_at,
                    (SELECT COUNT(*) FROM logical_assets a
                     WHERE a.origin_library_id = l.library_id AND a.is_deleted = 0 AND a.vault_state = 'none'),
                    (SELECT COUNT(*) FROM watch_roots r WHERE r.library_id = l.library_id)
             FROM libraries l
             ORDER BY l.is_primary DESC, l.created_at ASC",
        )?;
        let libraries: Vec<Value> = stmt
            .query_map([], |r| {
                Ok(json!({
                    "library_id": r.get::<_, String>(0)?,
                    "name": r.get::<_, String>(1)?,
                    "is_primary": r.get::<_, i64>(2)? != 0,
                    "merge_state": r.get::<_, String>(3)?,
                    "created_at": r.get::<_, String>(4)?,
                    "updated_at": r.get::<_, String>(5)?,
                    "asset_count": r.get::<_, i64>(6)?,
                    "root_count": r.get::<_, i64>(7)?,
                }))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let default_id = libraries
            .iter()
            .find(|l| l["merge_state"] == "active")
            .and_then(|l| l["library_id"].as_str())
            .map(str::to_string);
        Ok(json!({
            "db_path": db_path,
            "default_library_id": default_id,
            "libraries": libraries,
        }))
    }

    /// 列出资源库挂载的全部监听目录及其实时在线状态与资产数量。
    pub fn library_list_roots(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let _ = self.sync_watch_roots_online_state(Some(lib_id));
        let db = self.db.lock().unwrap();
        ensure_library(&db, lib_id)?;
        let mut stmt = db.conn.prepare(
            "SELECT r.root_id, r.library_id, r.display_name, r.abs_path, r.is_online,
                    r.auto_ingest_new, r.last_seen_at,
                    (SELECT COUNT(DISTINCT f.asset_id)
                     FROM file_instances f
                     JOIN logical_assets a ON a.asset_id = f.asset_id
                     WHERE f.watch_root_id = r.root_id AND a.is_deleted = 0 AND a.vault_state = 'none')
             FROM watch_roots r
             WHERE r.library_id = ?1
             ORDER BY r.created_at ASC",
        )?;
        let roots: Vec<Value> = stmt
            .query_map([lib_id], |r| {
                Ok(json!({
                    "root_id": r.get::<_, String>(0)?,
                    "origin_library_id": r.get::<_, String>(1)?,
                    "display_name": r.get::<_, String>(2)?,
                    "abs_path": r.get::<_, String>(3)?,
                    "is_online": r.get::<_, i64>(4)? != 0,
                    "auto_ingest_new": r.get::<_, i64>(5)? != 0,
                    "last_seen_at": r.get::<_, Option<String>>(6)?,
                    "asset_count": r.get::<_, i64>(7)?,
                }))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(json!({ "roots": roots }))
    }

    /// 移除只读监听目录（绝不删除磁盘物理原图，仅卸载该目录在索引库中的记录）。
    pub fn library_remove_root(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let root_id = req_str(&p, "root_id")?;
        let mut db = self.db.lock().unwrap();
        ensure_library(&db, lib_id)?;
        let tx = db.tx()?;
        let exists = tx
            .query_row(
                "SELECT 1 FROM watch_roots WHERE root_id = ?1 AND library_id = ?2",
                params![root_id, lib_id],
                |_| Ok(()),
            )
            .optional()?
            .is_some();
        ensure!(exists, "ASSET_NOT_FOUND");

        let affected_assets: Vec<String> = {
            let mut stmt = tx.prepare("SELECT DISTINCT asset_id FROM file_instances WHERE watch_root_id = ?1")?;
            let rows = stmt
                .query_map([root_id], |r| r.get::<_, String>(0))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            rows
        };

        tx.execute("DELETE FROM file_instances WHERE watch_root_id = ?1", [root_id])?;
        let mut removed_assets = 0usize;
        for aid in affected_assets {
            let remaining: i64 = tx.query_row(
                "SELECT COUNT(*) FROM file_instances WHERE asset_id = ?1",
                [&aid],
                |r| r.get(0),
            )?;
            let vaulted: bool = tx
                .query_row(
                    "SELECT vault_state != 'none' FROM logical_assets WHERE asset_id = ?1",
                    [&aid],
                    |r| r.get(0),
                )
                .unwrap_or(false);
            if remaining == 0 && !vaulted {
                for table in [
                    "fts_asset_search",
                    "asset_signals",
                    "analysis_semantic_vectors",
                    "analysis_capability_state",
                    "analysis_media_fingerprints",
                    "analysis_face_observations",
                    "analysis_video_segments",
                    "analysis_video_transcripts",
                    "analysis_user_tags",
                    "logical_assets",
                ] {
                    tx.execute(&format!("DELETE FROM {table} WHERE asset_id = ?1"), [&aid])?;
                }
                removed_assets += 1;
            }
        }
        tx.execute("DELETE FROM watch_roots WHERE root_id = ?1", [root_id])?;
        tx.commit()?;
        Ok(json!({ "removed_root_id": root_id, "removed_assets": removed_assets }))
    }

    /// 对指定或全部在线监听目录执行增量扫盘：自动入库新增文件、标记消失文件为 missing、恢复重现文件。
    pub fn library_rescan_root(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let target_root = p.get("root_id").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
        let _ = self.sync_watch_roots_online_state(Some(lib_id));

        let roots: Vec<(String, String, bool)> = {
            let db = self.db.lock().unwrap();
            ensure_library(&db, lib_id)?;
            let sql = if target_root.is_some() {
                "SELECT root_id, abs_path, is_online FROM watch_roots WHERE library_id = ?1 AND root_id = ?2"
            } else {
                "SELECT root_id, abs_path, is_online FROM watch_roots WHERE library_id = ?1"
            };
            let mut stmt = db.conn.prepare(sql)?;
            let map_row = |r: &rusqlite::Row<'_>| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)? != 0));
            if let Some(rid) = target_root {
                stmt.query_map(params![lib_id, rid], map_row)?.collect::<rusqlite::Result<Vec<_>>>()?
            } else {
                stmt.query_map([lib_id], map_row)?.collect::<rusqlite::Result<Vec<_>>>()?
            }
        };
        if target_root.is_some() && roots.is_empty() {
            return Err(anyhow!("ASSET_NOT_FOUND"));
        }

        let (mut total_added, mut total_missing, mut total_recovered) = (0usize, 0usize, 0usize);
        for (root_id, abs_path, is_online) in roots {
            if !is_online || !Path::new(&abs_path).is_dir() {
                if target_root.is_some() {
                    return Err(anyhow!("ROOT_OFFLINE"));
                }
                continue;
            }
            let (added, missing, recovered) = self.rescan_single_root(lib_id, &root_id, Path::new(&abs_path))?;
            total_added += added;
            total_missing += missing;
            total_recovered += recovered;
        }
        Ok(json!({
            "library_id": lib_id,
            "added_assets": total_added,
            "marked_missing": total_missing,
            "recovered_files": total_recovered,
        }))
    }

    /// 检测所有监听目录在磁盘上的真实上下线状态（外置盘热插拔感知），返回状态变更的目录数。
    pub fn sync_watch_roots_online_state(&self, library_id: Option<&str>) -> Result<usize> {
        let roots: Vec<(String, String, i64)> = {
            let db = self.db.lock().unwrap();
            let mut stmt = if library_id.is_some() {
                db.conn.prepare("SELECT root_id, abs_path, is_online FROM watch_roots WHERE library_id = ?1")?
            } else {
                db.conn.prepare("SELECT root_id, abs_path, is_online FROM watch_roots")?
            };
            let map_row = |r: &rusqlite::Row<'_>| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?));
            if let Some(lid) = library_id {
                stmt.query_map([lid], map_row)?.collect::<rusqlite::Result<Vec<_>>>()?
            } else {
                stmt.query_map([], map_row)?.collect::<rusqlite::Result<Vec<_>>>()?
            }
        };

        // 磁盘目录探测放在锁外，防止休眠外置盘阻塞全局 SQLite 互斥锁
        let updates: Vec<(String, i64)> = roots
            .into_iter()
            .filter_map(|(root_id, abs_path, was_online)| {
                let now_online = i64::from(Path::new(&abs_path).is_dir());
                (now_online != was_online).then_some((root_id, now_online))
            })
            .collect();
        if updates.is_empty() {
            return Ok(0);
        }

        let changed = updates.len();
        let now = Database::now();
        let db = self.db.lock().unwrap();
        for (root_id, now_online) in updates {
            if now_online == 1 {
                db.conn.execute(
                    "UPDATE watch_roots SET is_online = 1, last_seen_at = ?1 WHERE root_id = ?2",
                    params![now, root_id],
                )?;
            } else {
                db.conn.execute(
                    "UPDATE watch_roots SET is_online = 0 WHERE root_id = ?1",
                    [&root_id],
                )?;
            }
        }
        Ok(changed)
    }

    /// 供 `potagsd` 后台低频巡检调用：先感知外置盘热插拔，再对开启 `auto_ingest_new=1` 的在线目录增量扫盘。
    pub fn run_watch_roots_poll(&self) -> Result<usize> {
        let mut events = self.sync_watch_roots_online_state(None)?;
        let auto_roots: Vec<(String, String, String)> = {
            let db = self.db.lock().unwrap();
            let mut stmt = db.conn.prepare(
                "SELECT r.library_id, r.root_id, r.abs_path
                 FROM watch_roots r
                 JOIN libraries l ON l.library_id = r.library_id
                 WHERE r.is_online = 1 AND r.auto_ingest_new = 1 AND l.merge_state = 'active'",
            )?;
            let rows = stmt
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            rows
        };
        for (lib_id, root_id, abs_path) in auto_roots {
            if let Ok((added, missing, recovered)) = self.rescan_single_root(&lib_id, &root_id, Path::new(&abs_path)) {
                events += added + missing + recovered;
            }
        }
        Ok(events)
    }

    fn rescan_single_root(&self, library_id: &str, root_id: &str, root_path: &Path) -> Result<(usize, usize, usize)> {
        let Some(_scan_guard) = self.try_begin_root_scan(root_id) else {
            return Ok((0, 0, 0));
        };
        let existing: HashMap<String, (String, String, bool, i64, i64)> = {
            let db = self.db.lock().unwrap();
            let mut stmt = db.conn.prepare(
                "SELECT f.rel_path, f.file_id, f.hash_state, a.vault_state != 'none', f.byte_size, f.mtime_ns
                 FROM file_instances f
                 JOIN logical_assets a ON a.asset_id = f.asset_id
                 WHERE f.watch_root_id = ?1",
            )?;
            let rows = stmt
                .query_map([root_id], |r| Ok((r.get(0)?, (r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?))))?
                .collect::<rusqlite::Result<HashMap<_, _>>>()?;
            rows
        };
        let known_meta: HashMap<String, (i64, i64)> = existing
            .iter()
            .map(|(rel, (_, _, _, sz, mt))| (rel.clone(), (*sz, *mt)))
            .collect();
        let (changed_files, scanned_rels) = scanner::scan_root_incremental(root_path, &known_meta)?;
        let new_files: Vec<scanner::ScannedFile> = changed_files
            .into_iter()
            .filter(|f| !existing.contains_key(&f.rel_path))
            .collect();

        let mut db = self.db.lock().unwrap();
        let tx = db.tx()?;
        let now = Database::now();
        let added = if new_files.is_empty() {
            0
        } else {
            let n = scanner::insert_scanned(&tx, library_id, root_id, &new_files)?;
            if n > 0 {
                for (jtype, title) in [
                    ("blake3_hash", "计算内容指纹与精确去重"),
                    ("thumbnail_gen", "生成离线高清缩略图"),
                    ("ocr_extract", "识别图片与视频内文字 (OCR)"),
                    ("ai_provenance", "识别 AI 来源、物体与人脸"),
                    ("semantic_embed", "提取语义检索向量与自动标签"),
                ] {
                    let updated = tx.execute(
                        "UPDATE background_jobs
                         SET total_items = total_items + ?1,
                             status = CASE WHEN status = 'completed' THEN 'queued' ELSE status END,
                             updated_at = ?2
                         WHERE job_id = (
                             SELECT job_id FROM background_jobs
                             WHERE library_id = ?3 AND job_type = ?4
                             ORDER BY created_at DESC LIMIT 1
                         )",
                        params![n as i64, now, library_id, jtype],
                    )?;
                    if updated == 0 {
                        tx.execute(
                            "INSERT INTO background_jobs(job_id, library_id, job_type, title, status, schedule_policy, total_items, processed_items, failed_items, created_at, updated_at)
                             VALUES(?1, ?2, ?3, ?4, 'queued', 'idle_only', ?5, 0, 0, ?6, ?6)",
                            params![format!("job-{}", uuid()), library_id, jtype, title, n as i64, now],
                        )?;
                    }
                }
            }
            n
        };

        let mut marked_missing = 0usize;
        let mut recovered = 0usize;
        for (rel, (file_id, hash_state, is_vaulted, _, _)) in existing {
            if is_vaulted {
                continue;
            }
            if !scanned_rels.contains(&rel) && hash_state != "missing" {
                tx.execute("UPDATE file_instances SET hash_state = 'missing' WHERE file_id = ?1", [&file_id])?;
                marked_missing += 1;
            } else if scanned_rels.contains(&rel) && hash_state == "missing" {
                tx.execute("UPDATE file_instances SET hash_state = 'pending' WHERE file_id = ?1", [&file_id])?;
                recovered += 1;
            }
        }
        tx.execute("UPDATE watch_roots SET last_seen_at = ?1 WHERE root_id = ?2", params![now, root_id])?;
        tx.commit()?;
        Ok((added, marked_missing, recovered))
    }
}
