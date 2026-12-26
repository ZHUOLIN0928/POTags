use crate::{
    db::Database,
    engine::{uuid, Engine},
    query_ops::{ensure_library, ensure_library_conn},
    scan_cache::{root_key, Snapshot}, scan_index, scanner,
    vault_ops::req_str,
};
use anyhow::{anyhow, ensure, Result};
use rusqlite::{params, OptionalExtension};
use serde_json::{json, Value};
use std::path::Path;

impl Engine {
    /// 列出当前 `.sqlite` 数据库文件内包含的全部资源库及默认主库 ID（支撑 Obsidian 式多库切换与打开已有库目录）。
    pub fn library_list(&self) -> Result<Value> {
        let db_path = self.db_path().to_string_lossy().to_string();
        self.with_read_conn(|conn| {
            let mut stmt = conn.prepare(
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
        })
    }

    /// 列出资源库挂载的全部监听目录及其实时在线状态与资产数量。
    pub fn library_list_roots(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let _ = self.sync_watch_roots_online_state(Some(lib_id));
        self.with_read_conn(|conn| {
            ensure_library_conn(conn, lib_id)?;
            let mut stmt = conn.prepare(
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
        })
    }

    /// 移除只读监听目录（绝不删除磁盘物理原图，仅卸载该目录在索引库中的记录）。
    pub fn library_remove_root(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let root_id = req_str(&p, "root_id")?;
        let mut db = self.db_lock();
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

        scan_index::transfer_on_detach(&tx, root_id)?;
        // 批量集合删除：避免 65k 文件目录在逐资产循环里执行数十万次单行 DELETE 与 FTS5 全表扫描
        tx.execute_batch(
            "CREATE TEMP TABLE IF NOT EXISTS _detach_assets(asset_id TEXT PRIMARY KEY);
             DELETE FROM _detach_assets;",
        )?;
        tx.execute(
            "INSERT OR IGNORE INTO _detach_assets(asset_id)
             SELECT DISTINCT asset_id FROM file_instances WHERE watch_root_id = ?1",
            [root_id],
        )?;
        tx.execute("DELETE FROM file_instances WHERE watch_root_id = ?1", [root_id])?;
        tx.execute_batch(
            "DELETE FROM _detach_assets
             WHERE EXISTS (SELECT 1 FROM file_instances f WHERE f.asset_id = _detach_assets.asset_id)
                OR EXISTS (SELECT 1 FROM logical_assets a WHERE a.asset_id = _detach_assets.asset_id AND a.vault_state != 'none');",
        )?;
        let removed_assets: usize = tx.query_row("SELECT COUNT(*) FROM _detach_assets", [], |r| r.get(0))?;
        if removed_assets > 0 {
            crate::db::fts_delete_in_temp(&tx, "_detach_assets")?;
            for table in [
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
                tx.execute(&format!("DELETE FROM {table} WHERE asset_id IN (SELECT asset_id FROM _detach_assets)"), [])?;
            }
        }
        tx.execute_batch("DELETE FROM _detach_assets;")?;
        cleanup_orphan_face_identities(&tx, lib_id)?;
        crate::job_checkpoints::cancel_scans_for_detached_root(&tx, lib_id, root_id)?;
        tx.execute("DELETE FROM watch_roots WHERE root_id = ?1", [root_id])?;
        let now = Database::now();
        crate::job_checkpoints::reconcile_jobs_after_root_detach(&tx, lib_id, &now, "暂无监听目录")?;
        tx.commit()?;
        if removed_assets > 0 {
            crate::siglip2_vectors::clear_vector_cache();
        }
        Ok(json!({ "removed_root_id": root_id, "removed_assets": removed_assets }))
    }

    /// 一键清空当前图库全部索引、扫描缓存与僵尸任务（保留加密保险箱原件与硬盘物理原片）。
    pub fn library_clear_index(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let db_path = self.db_path();
        let (removed_roots, removed_assets, cleared_jobs, thumb_rels, has_vaulted) = {
            let mut db = self.db.lock().unwrap();
            ensure_library(&db, lib_id)?;
            let tx = db.tx()?;
            let now = Database::now();
            tx.execute_batch(
                "CREATE TEMP TABLE IF NOT EXISTS _clear_assets(asset_id TEXT PRIMARY KEY);
                 DELETE FROM _clear_assets;",
            )?;
            tx.execute(
                "INSERT OR IGNORE INTO _clear_assets(asset_id)
                 SELECT asset_id FROM logical_assets
                 WHERE origin_library_id = ?1 AND vault_state = 'none'",
                [lib_id],
            )?;
            let thumb_rels: Vec<String> = {
                let mut stmt = tx.prepare(
                    "SELECT thumb_rel_path FROM logical_assets
                     WHERE asset_id IN (SELECT asset_id FROM _clear_assets)
                       AND thumb_rel_path IS NOT NULL AND thumb_rel_path != ''",
                )?;
                let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
                rows.collect::<rusqlite::Result<Vec<_>>>()?
            };
            let removed_assets: usize = tx.query_row("SELECT COUNT(*) FROM _clear_assets", [], |r| r.get(0))?;
            tx.execute("DELETE FROM scan_aliases WHERE root_id IN (SELECT root_id FROM watch_roots WHERE library_id = ?1)", [lib_id])?;
            tx.execute("DELETE FROM scan_files WHERE library_id = ?1", [lib_id])?;
            tx.execute("DELETE FROM scan_events WHERE root_id IN (SELECT root_id FROM watch_roots WHERE library_id = ?1)", [lib_id])?;
            tx.execute("DELETE FROM scan_directories WHERE root_id IN (SELECT root_id FROM watch_roots WHERE library_id = ?1)", [lib_id])?;
            tx.execute("DELETE FROM scan_roots WHERE library_id = ?1", [lib_id])?;
            tx.execute("DELETE FROM file_instances WHERE watch_root_id IN (SELECT root_id FROM watch_roots WHERE library_id = ?1)", [lib_id])?;
            if removed_assets > 0 {
                crate::db::fts_delete_in_temp(&tx, "_clear_assets")?;
                for table in [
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
                    tx.execute(&format!("DELETE FROM {table} WHERE asset_id IN (SELECT asset_id FROM _clear_assets)"), [])?;
                }
            }
            tx.execute_batch("DELETE FROM _clear_assets;")?;
            tx.execute("DELETE FROM analysis_personal_concepts WHERE library_id = ?1", [lib_id])?;
            cleanup_orphan_face_identities(&tx, lib_id)?;
            tx.execute("DELETE FROM job_checkpoints WHERE library_id = ?1", [lib_id])?;
            let removed_roots = tx.execute("DELETE FROM watch_roots WHERE library_id = ?1", [lib_id])?;
            let cleared_jobs = crate::job_checkpoints::reconcile_jobs_after_root_detach(&tx, lib_id, &now, "索引已清空")?;
            let has_vaulted: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM logical_assets WHERE origin_library_id = ?1 AND vault_state != 'none')",
                [lib_id],
                |r| r.get(0),
            )?;
            tx.commit()?;
            let _ = db.conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);");
            (removed_roots, removed_assets, cleared_jobs, thumb_rels, has_vaulted)
        };
        crate::siglip2_vectors::clear_vector_cache();
        if db_path.as_os_str() != ":memory:" {
            if let Some(base_dir) = db_path.parent().filter(|d| !d.as_os_str().is_empty()) {
                for rel in thumb_rels {
                    if crate::scan_cache::safe_relative(&rel) {
                        let _ = std::fs::remove_file(base_dir.join(rel));
                    }
                }
                if !has_vaulted {
                    let _ = std::fs::remove_dir_all(base_dir.join("thumbs"));
                }
            }
        }
        Ok(json!({
            "library_id": lib_id,
            "removed_roots": removed_roots,
            "removed_assets": removed_assets,
            "cleared_jobs": cleared_jobs,
        }))
    }

    /// 对指定或全部在线监听目录执行增量扫盘：自动入库新增文件、标记消失文件为 missing、恢复重现文件。
    pub fn library_rescan_root(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let target_root = p.get("root_id").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
        let _ = self.sync_watch_roots_online_state(Some(lib_id));

        let roots: Vec<(String, String, bool)> = self.with_read_conn(|conn| {
            ensure_library_conn(conn, lib_id)?;
            let sql = if target_root.is_some() {
                "SELECT root_id, abs_path, is_online FROM watch_roots WHERE library_id = ?1 AND root_id = ?2"
            } else {
                "SELECT root_id, abs_path, is_online FROM watch_roots WHERE library_id = ?1"
            };
            let mut stmt = conn.prepare(sql)?;
            let map_row = |r: &rusqlite::Row<'_>| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)? != 0));
            if let Some(rid) = target_root {
                Ok(stmt.query_map(params![lib_id, rid], map_row)?.collect::<rusqlite::Result<Vec<_>>>()?)
            } else {
                Ok(stmt.query_map([lib_id], map_row)?.collect::<rusqlite::Result<Vec<_>>>()?)
            }
        })?;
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
            let (added, missing, recovered) = self.rescan_single_root(lib_id, &root_id, Path::new(&abs_path),false)?;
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
        let roots: Vec<(String, String, i64, Option<String>)> = self.with_read_conn(|conn| {
            let mut stmt = if library_id.is_some() {
                conn.prepare("SELECT r.root_id, r.abs_path, r.is_online, s.identity FROM watch_roots r LEFT JOIN scan_roots s USING(root_id) WHERE r.library_id = ?1")?
            } else {
                conn.prepare("SELECT r.root_id, r.abs_path, r.is_online, s.identity FROM watch_roots r LEFT JOIN scan_roots s USING(root_id)")?
            };
            let map_row = |r: &rusqlite::Row<'_>| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?, r.get::<_, i64>(2)?, r.get::<_, Option<String>>(3)?));
            if let Some(lid) = library_id {
                Ok(stmt.query_map([lid], map_row)?.collect::<rusqlite::Result<Vec<_>>>()?)
            } else {
                Ok(stmt.query_map([], map_row)?.collect::<rusqlite::Result<Vec<_>>>()?)
            }
        })?;

        // 磁盘目录探测放在锁外，防止休眠外置盘阻塞全局 SQLite 互斥锁
        let updates: Vec<(String, i64, Option<String>)> = roots
            .into_iter()
            .filter_map(|(root_id, abs_path, was_online, binding)| {
                let current_key = root_key(Path::new(&abs_path));
                let matched = current_key
                    .as_deref()
                    .is_some_and(|key| binding.as_deref().is_none_or(|old| crate::scan_cache::root_key_matches(old, key)));
                let now_online = i64::from(matched);
                let upgraded_key = match (matched, binding.as_deref(), current_key) {
                    (true, Some(old), Some(new_k)) if old != new_k => Some(new_k),
                    _ => None,
                };
                (now_online != was_online || upgraded_key.is_some()).then_some((root_id, now_online, upgraded_key))
            })
            .collect();
        if updates.is_empty() {
            return Ok(0);
        }

        let changed = updates.len();
        let now = Database::now();
        let mut db = self.db_lock();
        let tx = db.conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        for (root_id, now_online, upgraded_key) in updates {
            if let Some(ref new_key) = upgraded_key {
                let _ = tx.execute("UPDATE scan_roots SET identity = ?1 WHERE root_id = ?2", params![new_key, root_id]);
            }
            tx.execute("DELETE FROM scan_events WHERE root_id=?1", [&root_id])?;
            if now_online == 1 {
                tx.execute(
                    "UPDATE watch_roots SET is_online = 1, last_seen_at = ?1 WHERE root_id = ?2",
                    params![now, root_id],
                )?;
            } else {
                tx.execute(
                    "UPDATE watch_roots SET is_online = 0 WHERE root_id = ?1",
                    [&root_id],
                )?;
            }
        }
        tx.commit()?;
        Ok(changed)
    }

    /// 供 `potagsd` 后台低频巡检调用：先感知外置盘热插拔，再对开启 `auto_ingest_new=1` 的在线目录增量扫盘。
    pub fn run_watch_roots_poll(&self) -> Result<usize> {
        let mut events = self.sync_watch_roots_online_state(None)?;
        let auto_roots: Vec<(String, String, String)> = self.with_read_conn(|conn| {
            let mut stmt = conn.prepare(
                "WITH pending_scans AS MATERIALIZED (
                     SELECT c.library_id, json_extract(c.cursor_json, '$.root_id') AS root_id,
                            json_extract(c.cursor_json, '$.abs_path') AS abs_path
                     FROM job_checkpoints c
                     JOIN background_jobs j ON j.library_id = c.library_id AND j.job_type = 'quick_scan'
                       AND j.job_id = CASE WHEN json_valid(c.cursor_json)
                                      THEN json_extract(c.cursor_json, '$.scan_job_id') END
                     WHERE c.job_type IN ('quick_scan', 'quick_scan:' || j.job_id)
                       AND c.phase = 'scanning' AND j.status IN ('queued', 'running', 'paused')
                 )
                 SELECT r.library_id, r.root_id, r.abs_path
                 FROM watch_roots r
                 JOIN libraries l ON l.library_id = r.library_id
                 LEFT JOIN pending_scans p ON p.library_id = r.library_id AND p.root_id = r.root_id
                    AND p.abs_path = r.abs_path
                 WHERE r.is_online = 1 AND r.auto_ingest_new = 1 AND l.merge_state = 'active'
                    AND p.root_id IS NULL",
            )?;
            let rows = stmt
                .query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            Ok(rows)
        })?;
        for (lib_id, root_id, abs_path) in auto_roots {
            if let Ok((added, missing, recovered)) = self.rescan_single_root(&lib_id, &root_id, Path::new(&abs_path),true) {
                events += added + missing + recovered;
            }
        }
        Ok(events)
    }

    fn rescan_single_root(&self, library_id: &str, root_id: &str, root_path: &Path, automatic: bool) -> Result<(usize, usize, usize)> {
        let Some(_scan_guard) = self.try_begin_root_scan(root_id) else {
            return Ok((0, 0, 0));
        };
        let mut snapshot = Snapshot::new(root_path)?;
        let dirty_plan = if automatic {
            match snapshot.plan_changes(self, root_path, root_id)? {
                crate::scan_cache::ChangePlan::Clean => return Ok((0, 0, 0)),
                crate::scan_cache::ChangePlan::Dirty { dirs, prev_dirs } => Some((dirs, prev_dirs)),
                crate::scan_cache::ChangePlan::FullScan => None,
            }
        } else {
            None
        };
        let existing = self.with_read_conn(|conn| scan_index::existing(conn, root_id))?;
        let volatile_inode = snapshot.volatile_inode;
        let is_unchanged = |rel: &str, size: i64, time: i64, key: &str| {
            existing.get(rel).is_some_and(|old| old.unchanged_for_fs(size, time, key, volatile_inode))
        };
        let (dirty_scope, mut files, seen) = match dirty_plan {
            Some((dirs, prev_dirs)) => match snapshot.scan_dirty(root_path, &dirs, &prev_dirs, &is_unchanged)? {
                Some((f, s)) => (Some(dirs), f, s),
                None => {
                    snapshot.reset_for_full_scan();
                    let (f, s) = scanner::scan_selected(root_path, &mut snapshot, is_unchanged)?;
                    (None, f, s)
                }
            },
            None => {
                let (f, s) = scanner::scan_selected(root_path, &mut snapshot, is_unchanged)?;
                (None, f, s)
            }
        };
        let precomputed = scan_index::precompute_payload_hashes(&files, &existing);
        let mut db = self.db_lock();
        let tx = db.conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        // A detach/remap while filesystem work was in progress invalidates the result.
        let stored_row: Option<Option<String>> = tx
            .query_row(
                "SELECT s.identity FROM watch_roots r LEFT JOIN scan_roots s USING(root_id)
                 WHERE r.library_id=?1 AND r.root_id=?2 AND r.abs_path=?3 AND r.is_online=1",
                params![library_id, root_id, root_path.to_string_lossy()],
                |r| r.get(0),
            )
            .optional()?;
        let Some(stored_identity) = stored_row else {
            return Err(anyhow!("ROOT_OFFLINE"));
        };
        if let Some(ref old_key) = stored_identity {
            ensure!(crate::scan_cache::root_key_matches(old_key, &snapshot.key), "ROOT_OFFLINE");
            if old_key != &snapshot.key {
                tx.execute("UPDATE scan_roots SET identity = ?1 WHERE root_id = ?2", params![snapshot.key, root_id])?;
            }
        }
        let now = Database::now();
        let (marked_missing, recovered, modified) = match &dirty_scope {
            Some(dirs) => crate::scan_cache::reconcile_dirty_with_hashes(
                &tx,
                library_id,
                root_id,
                &existing,
                &seen,
                &files,
                dirs,
                Some(&precomputed),
            )?,
            None => scan_index::reconcile_with_hashes(
                &tx,
                library_id,
                root_id,
                &existing,
                &seen,
                &files,
                Some(&precomputed),
            )?,
        };
        files.retain(|f| !existing.contains_key(&f.rel_path));
        let added = scanner::insert_scanned(&tx, library_id, root_id, &files)?;
        let n = added + modified;
        if n > 0 {
            let active_total: i64 = tx.query_row(
                "SELECT COUNT(DISTINCT a.asset_id)
                 FROM logical_assets a
                 JOIN file_instances f ON f.asset_id = a.asset_id
                 JOIN watch_roots r ON r.root_id = f.watch_root_id
                 WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
                   AND a.vault_state = 'none' AND a.is_deleted = 0",
                [library_id],
                |r| r.get(0),
            )?;
            for (jtype, title) in [
                ("blake3_hash", "计算内容指纹与精确去重"),
                ("thumbnail_gen", "生成离线高清缩略图"),
                ("ocr_extract", "识别图片与视频内文字 (OCR)"),
                ("ai_provenance", "识别 AI 来源、物体与人脸"),
                ("semantic_embed", "提取语义检索向量与自动标签"),
            ] {
                let keep_id: Option<String> = tx
                    .query_row(
                        "SELECT job_id FROM background_jobs
                         WHERE library_id = ?1 AND job_type = ?2
                         ORDER BY created_at DESC, job_id DESC LIMIT 1",
                        params![library_id, jtype],
                        |r| r.get(0),
                    )
                    .optional()?;
                if let Some(job_id) = keep_id {
                    tx.execute(
                        "DELETE FROM background_jobs
                         WHERE library_id = ?1 AND job_type = ?2 AND job_id != ?3",
                        params![library_id, jtype, job_id],
                    )?;
                    tx.execute(
                        "UPDATE background_jobs
                         SET total_items = ?1,
                             processed_items = MIN(processed_items, ?1),
                             status = CASE WHEN status = 'completed' THEN 'queued' ELSE status END,
                             updated_at = ?2
                         WHERE job_id = ?3",
                        params![active_total.max(0), now, job_id],
                    )?;
                } else {
                    tx.execute(
                        "INSERT INTO background_jobs(job_id, library_id, job_type, title, status, schedule_policy, total_items, processed_items, failed_items, created_at, updated_at)
                         VALUES(?1, ?2, ?3, ?4, 'queued', 'idle_only', ?5, 0, 0, ?6, ?6)",
                        params![format!("job-{}", uuid()), library_id, jtype, title, active_total.max(0), now],
                    )?;
                }
            }
        }
        snapshot.save(&tx,library_id,root_id)?;
        tx.execute("UPDATE watch_roots SET last_seen_at=?1, last_scanned_at=?1 WHERE root_id=?2", params![now, root_id])?;
        tx.commit()?;
        Ok((added, marked_missing, recovered))
    }
}

/// 清理已无任何照片引用的孤儿人物记录与偏好/负样本。
fn cleanup_orphan_face_identities(tx: &rusqlite::Transaction<'_>, lib_id: &str) -> Result<()> {
    tx.execute(
        "DELETE FROM analysis_face_prefs
         WHERE identity_id IN (
             SELECT i.identity_id FROM analysis_face_identities i
             WHERE i.library_id = ?1
               AND NOT EXISTS (SELECT 1 FROM analysis_face_observations o WHERE o.identity_id = i.identity_id)
         )",
        [lib_id],
    )?;
    tx.execute(
        "DELETE FROM analysis_face_rejections
         WHERE rejected_identity_id IN (
             SELECT i.identity_id FROM analysis_face_identities i
             WHERE i.library_id = ?1
               AND NOT EXISTS (SELECT 1 FROM analysis_face_observations o WHERE o.identity_id = i.identity_id)
         )",
        [lib_id],
    )?;
    tx.execute(
        "DELETE FROM analysis_face_identities
         WHERE library_id = ?1
           AND NOT EXISTS (SELECT 1 FROM analysis_face_observations o WHERE o.identity_id = analysis_face_identities.identity_id)",
        [lib_id],
    )?;
    Ok(())
}
