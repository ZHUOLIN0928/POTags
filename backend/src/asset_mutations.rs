use crate::{
    db::Database,
    engine::{asset_json_from_row, uuid, Engine},
    query_ops::{ensure_library, resolve_alias, ASSET_COLS, ASSET_JOIN},
    semantic_tags::rebuild_asset_tags_fts,
    vault_ops::{req_str, req_str_array},
};
use anyhow::{anyhow, ensure, Result};
use rusqlite::{params, OptionalExtension};
use serde_json::{json, Value};

impl Engine {
    /// 更新资产基础属性（收藏 / 1-5 星评分），立即落盘 SQLite。
    pub fn assets_update(&self, p: Value) -> Result<Value> {
        let raw_id = req_str(&p, "asset_id")?;
        let is_fav = p.get("is_favorite").and_then(Value::as_bool);
        let rating = p.get("rating").and_then(Value::as_i64).map(|r| r.clamp(0, 5));
        ensure!(is_fav.is_some() || rating.is_some(), "INVALID_PARAMS");

        let db = self.db_lock();
        let asset_id = resolve_alias(&db.conn, raw_id)?;
        let exists = db
            .conn
            .query_row("SELECT 1 FROM logical_assets WHERE asset_id = ?1 AND is_deleted = 0", [&asset_id], |_| Ok(()))
            .optional()?
            .is_some();
        ensure!(exists, "ASSET_NOT_FOUND");
        let now = Database::now();
        if let Some(fav) = is_fav {
            db.conn.execute(
                "UPDATE logical_assets SET is_favorite = ?1, updated_at = ?2 WHERE asset_id = ?3",
                params![i64::from(fav), now, asset_id],
            )?;
        }
        if let Some(r) = rating {
            db.conn.execute(
                "UPDATE logical_assets SET rating = ?1, updated_at = ?2 WHERE asset_id = ?3",
                params![r, now, asset_id],
            )?;
        }
        let sql = format!(
            "SELECT {ASSET_COLS} FROM logical_assets a {ASSET_JOIN}
             WHERE a.asset_id = ?1 GROUP BY a.asset_id"
        );
        let asset = db.conn.query_row(&sql, [&asset_id], asset_json_from_row)?;
        Ok(json!({ "asset": asset }))
    }

    /// 软删除（仅从资源库移入废纸篓，绝不删除磁盘物理原图）。
    pub fn assets_trash(&self, p: Value) -> Result<Value> {
        let raw_ids = req_str_array(&p, "asset_ids")?;
        let mut db = self.db_lock();
        let tx = db.tx()?;
        let now = Database::now();
        let mut count = 0usize;
        for raw in raw_ids {
            let aid = resolve_alias(&tx, &raw)?;
            let changed = tx.execute(
                "UPDATE logical_assets SET is_deleted = 1, updated_at = ?1 WHERE asset_id = ?2 AND is_deleted = 0",
                params![now, aid],
            )?;
            if changed > 0 {
                crate::db::fts_delete_asset(&tx, &aid)?;
                count += 1;
            }
        }
        tx.commit()?;
        if count > 0 {
            crate::siglip2_vectors::clear_vector_cache();
        }
        Ok(json!({ "trashed": count }))
    }

    /// 从废纸篓恢复软删除的资产并重建 FTS5 索引。
    pub fn assets_restore(&self, p: Value) -> Result<Value> {
        let raw_ids = req_str_array(&p, "asset_ids")?;
        let mut db = self.db_lock();
        let tx = db.tx()?;
        let now = Database::now();
        let mut count = 0usize;
        for raw in raw_ids {
            let aid = resolve_alias(&tx, &raw)?;
            let changed = tx.execute(
                "UPDATE logical_assets SET is_deleted = 0, updated_at = ?1 WHERE asset_id = ?2 AND is_deleted = 1",
                params![now, aid],
            )?;
            if changed > 0 {
                let vault_state: String = tx.query_row(
                    "SELECT vault_state FROM logical_assets WHERE asset_id = ?1",
                    [&aid],
                    |r| r.get(0),
                )?;
                if vault_state == "none" {
                    rebuild_asset_tags_fts(&tx, &aid)?;
                    if let Ok(ocr) = tx.query_row(
                        "SELECT text_summary FROM asset_signals WHERE asset_id = ?1 AND signal_type = 'ocr_text' AND text_summary IS NOT NULL LIMIT 1",
                        [&aid],
                        |r| r.get::<_, String>(0),
                    ) {
                        crate::db::fts_update_column(&tx, &aid, "ocr_text", &crate::text_index::tokenize(&ocr))?;
                    }
                }
                count += 1;
            }
        }
        tx.commit()?;
        if count > 0 {
            crate::siglip2_vectors::clear_vector_cache();
        }
        Ok(json!({ "restored": count }))
    }

    pub fn albums_create(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let title = req_str(&p, "title")?;
        let db = self.db_lock();
        ensure_library(&db, lib_id)?;
        let album_id = format!("album-{}", uuid());
        let now = Database::now();
        db.conn.execute(
            "INSERT INTO albums(album_id, origin_library_id, title, album_kind, sort_order, created_at, updated_at)
             VALUES(?1, ?2, ?3, 'user_manual', 0, ?4, ?4)",
            params![album_id, lib_id, title, now],
        )?;
        Ok(json!({
            "album_id": album_id, "origin_library_id": lib_id, "title": title,
            "album_kind": "user_manual", "system_symbol": "photo.stack", "asset_count": 0
        }))
    }

    pub fn albums_rename(&self, p: Value) -> Result<Value> {
        let album_id = req_str(&p, "album_id")?;
        let title = req_str(&p, "title")?;
        let db = self.db_lock();
        let changed = db.conn.execute(
            "UPDATE albums SET title = ?1, updated_at = ?2 WHERE album_id = ?3",
            params![title, Database::now(), album_id],
        )?;
        ensure!(changed > 0, "ASSET_NOT_FOUND");
        Ok(json!({ "album_id": album_id, "title": title }))
    }

    pub fn albums_delete(&self, p: Value) -> Result<Value> {
        let album_id = req_str(&p, "album_id")?;
        let db = self.db_lock();
        let changed = db.conn.execute("DELETE FROM albums WHERE album_id = ?1", [album_id])?;
        ensure!(changed > 0, "ASSET_NOT_FOUND");
        Ok(json!({ "deleted": true, "album_id": album_id }))
    }

    pub fn albums_add_assets(&self, p: Value) -> Result<Value> {
        let album_id = req_str(&p, "album_id")?;
        let raw_ids = req_str_array(&p, "asset_ids")?;
        let mut db = self.db_lock();
        let tx = db.tx()?;
        let exists = tx
            .query_row("SELECT 1 FROM albums WHERE album_id = ?1", [album_id], |_| Ok(()))
            .optional()?
            .is_some();
        ensure!(exists, "ASSET_NOT_FOUND");
        let now = Database::now();
        let mut added = 0usize;
        for raw in raw_ids {
            let aid = resolve_alias(&tx, &raw)?;
            let ok = tx.execute(
                "INSERT OR IGNORE INTO album_assets(album_id, asset_id, origin_library_id, added_at)
                 SELECT ?1, asset_id, origin_library_id, ?3 FROM logical_assets WHERE asset_id = ?2 AND is_deleted = 0",
                params![album_id, aid, now],
            )?;
            added += ok;
        }
        tx.execute(
            "UPDATE albums SET cover_asset_id = COALESCE(cover_asset_id,
                (SELECT asset_id FROM album_assets WHERE album_id = ?1 ORDER BY added_at ASC LIMIT 1)),
                updated_at = ?2 WHERE album_id = ?1",
            params![album_id, now],
        )?;
        tx.commit()?;
        Ok(json!({ "album_id": album_id, "added": added }))
    }

    pub fn albums_remove_assets(&self, p: Value) -> Result<Value> {
        let album_id = req_str(&p, "album_id")?;
        let raw_ids = req_str_array(&p, "asset_ids")?;
        let mut db = self.db_lock();
        let tx = db.tx()?;
        let mut removed = 0usize;
        for raw in raw_ids {
            let aid = resolve_alias(&tx, &raw)?;
            removed += tx.execute(
                "DELETE FROM album_assets WHERE album_id = ?1 AND asset_id = ?2",
                params![album_id, aid],
            )?;
        }
        tx.execute("UPDATE albums SET updated_at = ?1 WHERE album_id = ?2", params![Database::now(), album_id])?;
        tx.commit()?;
        Ok(json!({ "album_id": album_id, "removed": removed }))
    }

    /// 单任务级别暂停/恢复（匹配前端左下角任务卡片单条控制按钮）。
    pub fn jobs_toggle_pause(&self, p: Value) -> Result<Value> {
        let job_id = req_str(&p, "job_id")?;
        let mut db = self.db_lock();
        let tx = db.tx()?;
        if let Some(next) = crate::video_pending::toggle_video_timeline_pause(&tx, job_id)? {
            tx.commit()?;
            return Ok(json!({ "job_id": job_id, "status": next }));
        }
        let (status, library_id, job_type): (String, String, String) = tx
            .query_row(
                "SELECT status, library_id, job_type FROM background_jobs WHERE job_id = ?1",
                [job_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?
            .ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?;
        if status == "failed" && job_type == "quick_scan" {
            let paused: bool = tx.query_row(
                "SELECT EXISTS(SELECT 1 FROM analysis_library_policy WHERE library_id = ?1 AND policy = 'paused')",
                [&library_id],
                |r| r.get(0),
            )?;
            let next = if paused { "paused" } else { "queued" };
            crate::job_checkpoints::retry_scan(&tx, &library_id, job_id, next, &Database::now())?;
            tx.commit()?;
            return Ok(json!({ "job_id": job_id, "status": next }));
        }
        let next = match status.as_str() {
            "running" | "queued" => "paused",
            "paused" | "failed" => "queued",
            other => other,
        };
        tx.execute(
            "UPDATE background_jobs SET status = ?1, updated_at = ?2 WHERE job_id = ?3",
            params![next, Database::now(), job_id],
        )?;
        tx.commit()?;
        Ok(json!({ "job_id": job_id, "status": next }))
    }

    /// 单任务级别重试（清零失败计数、清除失败能力标记并重新入队）。
    pub fn jobs_retry(&self, p: Value) -> Result<Value> {
        let job_id = req_str(&p, "job_id")?;
        let force_all = p.get("force_all").and_then(Value::as_bool).unwrap_or(false);
        let mut db = self.db_lock();
        let tx = db.tx()?;
        if let Some(lib_id) = job_id.strip_prefix(crate::video_pending::VIDEO_TIMELINE_JOB_PREFIX) {
            let exists = tx.query_row("SELECT 1 FROM libraries WHERE library_id = ?1", [lib_id], |_| Ok(())).optional()?.is_some();
            ensure!(exists, "ASSET_NOT_FOUND");
            let result = Self::requeue_library_job(&tx, lib_id, "video_timeline", Some(job_id), force_all)?;
            tx.commit()?;
            return Ok(result);
        }
        let (library_id, job_type): (String, String) = tx
            .query_row(
                "SELECT library_id, job_type FROM background_jobs WHERE job_id = ?1",
                [job_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?
            .ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?;
        let result = Self::requeue_library_job(&tx, &library_id, &job_type, Some(job_id), force_all)?;
        tx.commit()?;
        Ok(result)
    }

    /// 手动触发全库或指定任务重新识别（支持 `semantic_embed` / `ocr_extract` / `ai_provenance` / `thumbnail_gen` / `all`）。
    pub fn jobs_reanalyze(&self, p: Value) -> Result<Value> {
        let library_id = req_str(&p, "library_id")?;
        let job_type = p
            .get("job_type")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("semantic_embed");
        let force_all = p.get("force_all").and_then(Value::as_bool).unwrap_or(true);
        let mut db = self.db_lock();
        let tx = db.tx()?;
        let result = Self::requeue_library_job(&tx, library_id, job_type, None, force_all)?;
        tx.commit()?;
        Ok(result)
    }

    pub fn jobs_prioritize(&self, p: Value) -> Result<Value> {
        let mut db = self.db_lock();
        let tx = db.tx()?;
        let result = crate::video_pending::jobs_prioritize_in_tx(&tx, &p)?;
        tx.commit()?;
        Ok(result)
    }

    fn requeue_library_job(
        tx: &rusqlite::Transaction<'_>,
        library_id: &str,
        job_type: &str,
        target_job_id: Option<&str>,
        force_all: bool,
    ) -> Result<Value> {
        let now = Database::now();
        // 单项重试不等于切换全库策略。保持暂停，直到用户显式恢复后台处理。
        let paused: bool = tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM analysis_library_policy WHERE library_id = ?1 AND policy = 'paused')",
            [library_id],
            |r| r.get(0),
        )?;
        // 仅显式的全量重新识别延续原有“立即启动”约定，其他已暂停的任务仍保持暂停。
        let resume = paused && target_job_id.is_none() && force_all;
        if resume {
            tx.execute(
                "UPDATE analysis_library_policy SET policy = 'immediate', updated_at = ?1 WHERE library_id = ?2",
                params![now, library_id],
            )?;
            if matches!(
                job_type,
                "semantic_embed"
                    | "ocr_extract"
                    | "ai_provenance"
                    | "face_cluster"
                    | "faces_sface"
                    | "quality_dedup"
                    | "yolox"
                    | "video_timeline"
                    | "all"
            ) {
                // Analysis only accepts verified files. A forced resume must not
                // leave its required hash work paused; unrelated jobs stay paused.
                tx.execute(
                    "UPDATE background_jobs SET status = 'queued', updated_at = ?1
                     WHERE library_id = ?2 AND job_type = 'blake3_hash' AND status = 'paused'
                       AND EXISTS (
                           SELECT 1 FROM file_instances f
                           JOIN watch_roots r ON r.root_id = f.watch_root_id
                           JOIN logical_assets a ON a.asset_id = f.asset_id
                           WHERE r.library_id = ?2 AND r.is_online = 1
                             AND f.role = 'primary' AND f.hash_state = 'pending'
                             AND a.vault_state = 'none' AND a.is_deleted = 0
                       )",
                    params![now, library_id],
                )?;
            }
        }
        let status = if paused && !resume { "paused" } else { "queued" };
        let online_total: i64 = tx.query_row(
            "SELECT COUNT(DISTINCT a.asset_id)
             FROM logical_assets a
             JOIN file_instances f ON f.asset_id = a.asset_id
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
               AND a.vault_state = 'none' AND a.is_deleted = 0",
            [library_id],
            |r| r.get(0),
        )?;
        if job_type == "video_timeline" {
            return crate::video_pending::requeue_video_timeline_in_tx(tx, library_id, target_job_id, force_all, status, &now);
        }
        if job_type == "quick_scan" {
            let job_id = target_job_id.ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
            ensure!(!force_all, "INVALID_PARAMS");
            crate::job_checkpoints::retry_scan(tx, library_id, job_id, status, &now)?;
            return Ok(json!({
                "job_id":job_id, "job_type":job_type, "force_all":false,
                "online_total":online_total, "cleared_capabilities":0, "status":status
            }));
        }
        let asset_scope_sql = "SELECT DISTINCT a.asset_id
             FROM logical_assets a
             JOIN file_instances f ON f.asset_id = a.asset_id
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
               AND a.vault_state = 'none' AND a.is_deleted = 0";

        let cleared_assets: usize = match job_type {
            "semantic_embed" | "all" => {
                if force_all {
                    let n = tx.execute(
                        &format!(
                            "DELETE FROM analysis_capability_state
                             WHERE asset_id IN ({asset_scope_sql})
                               AND capability IN ('siglip2', 'auto_tags', 'yolox', 'video_timeline', 'video_siglip2')"
                        ),
                        [library_id],
                    )?;
                    tx.execute(
                        &format!(
                            "DELETE FROM analysis_semantic_vectors
                             WHERE asset_id IN ({asset_scope_sql})"
                        ),
                        [library_id],
                    )?;
                    tx.execute(
                        &format!(
                            "DELETE FROM asset_signals
                             WHERE asset_id IN ({asset_scope_sql})
                               AND signal_type = 'semantic_embedding'"
                        ),
                        [library_id],
                    )?;
                    n
                } else {
                    // 仅清理失败项或有标记但缺少真实向量的僵尸项
                    let n1 = tx.execute(
                        &format!(
                            "DELETE FROM analysis_capability_state
                             WHERE asset_id IN ({asset_scope_sql})
                               AND capability IN ('siglip2', 'auto_tags', 'yolox', 'video_timeline', 'video_siglip2')
                               AND (status != 'done'
                                    OR (capability IN ('siglip2', 'video_siglip2') AND NOT EXISTS (
                                        SELECT 1 FROM analysis_semantic_vectors v
                                        WHERE v.asset_id = analysis_capability_state.asset_id AND v.model_name = ?2
                                    )))"
                        ),
                        params![library_id, crate::siglip2::SIGLIP2_MODEL_NAME],
                    )?;
                    n1
                }
            }
            "ocr_extract" | "ai_provenance" => {
                let status_cond = if force_all { "" } else { " AND status != 'done'" };
                tx.execute(
                    &format!(
                        "DELETE FROM analysis_capability_state
                         WHERE asset_id IN ({asset_scope_sql})
                           AND capability IN ('core_vision', 'quality_dedup', 'yolox', 'faces_sface', 'privacy_guard', 'video_timeline'){status_cond}"
                    ),
                    [library_id],
                )?
            }
            "face_cluster" | "faces_sface" => {
                let status_cond = if force_all { "" } else { " AND status != 'done'" };
                tx.execute(
                    &format!(
                        "DELETE FROM analysis_capability_state
                         WHERE asset_id IN ({asset_scope_sql})
                           AND capability = 'faces_sface'{status_cond}"
                    ),
                    [library_id],
                )?
            }
            "quality_dedup" | "yolox" | "video_timeline" => {
                let status_cond = if force_all { "" } else { " AND status != 'done'" };
                tx.execute(
                    &format!(
                        "DELETE FROM analysis_capability_state
                         WHERE asset_id IN ({asset_scope_sql})
                           AND capability = ?2{status_cond}"
                    ),
                    params![library_id, job_type],
                )?
            }
            "thumbnail_gen" => {
                if force_all {
                    tx.execute(
                        &format!(
                            "UPDATE logical_assets SET thumb_rel_path = NULL, updated_at = ?2
                             WHERE asset_id IN ({asset_scope_sql})"
                        ),
                        params![library_id, now],
                    )?
                } else {
                    tx.execute(
                        &format!(
                            "UPDATE logical_assets SET thumb_rel_path = NULL, updated_at = ?2
                             WHERE asset_id IN ({asset_scope_sql}) AND thumb_rel_path = ''"
                        ),
                        params![library_id, now],
                    )?
                }
            }
            "blake3_hash" => tx.execute(
                "UPDATE file_instances SET hash_state = 'pending'
                 WHERE watch_root_id IN (SELECT root_id FROM watch_roots WHERE library_id = ?1 AND is_online = 1)
                   AND asset_id IN (SELECT asset_id FROM logical_assets WHERE is_deleted = 0 AND vault_state = 'none')
                   AND (hash_state = 'missing' OR ?2 = 1)",
                params![library_id, i64::from(force_all)],
            )?,
            _ => 0,
        };

        let target_kinds: Vec<(&str, &str)> = match job_type {
            "all" => vec![
                ("semantic_embed", "SigLIP2 开放语义向量"),
                ("ocr_extract", "OCR 文字提取"),
                ("ai_provenance", "AI 来源与 C2PA 识别"),
            ],
            "semantic_embed" => vec![("semantic_embed", "SigLIP2 开放语义向量")],
            "ocr_extract" => vec![("ocr_extract", "OCR 文字提取")],
            "ai_provenance" => vec![("ai_provenance", "AI 来源与 C2PA 识别")],
            "thumbnail_gen" => vec![("thumbnail_gen", "离线缩略图生成")],
            "blake3_hash" => vec![("blake3_hash", "BLAKE3 指纹校验")],
            "face_cluster" | "faces_sface" | "quality_dedup" | "yolox" | "video_timeline" => {
                vec![("ocr_extract", "OCR 文字提取")]
            }
            other => vec![(other, other)],
        };

        let mut last_job_id = String::new();
        for (kind, title) in target_kinds {
            let updated_id: Option<String> = tx
                .query_row(
                    "UPDATE background_jobs
                     SET status = ?1, failed_items = 0, error_message = NULL,
                         total_items = MAX(?2, 0),
                         processed_items = CASE WHEN ?3 = 1 OR processed_items >= MAX(?2, 1) THEN 0 ELSE processed_items END,
                         updated_at = ?4
                     WHERE job_id = COALESCE(?5, (
                         SELECT job_id FROM background_jobs
                         WHERE library_id = ?6 AND job_type = ?7
                         ORDER BY created_at, job_id LIMIT 1
                     )) AND library_id = ?6 AND job_type = ?7
                     RETURNING job_id",
                    params![status, online_total, i64::from(force_all), now, target_job_id, library_id, kind],
                    |r| r.get(0),
                )
                .optional()?;
            if let Some(id) = updated_id {
                last_job_id = id;
            } else {
                ensure!(target_job_id.is_none(), "ASSET_NOT_FOUND");
                let new_id = format!("job-{}", crate::engine::uuid());
                tx.execute(
                    "INSERT INTO background_jobs(job_id, library_id, job_type, title, status, schedule_policy, total_items, processed_items, failed_items, current_item_label, created_at, updated_at)
                     VALUES(?1, ?2, ?3, ?4, ?5, 'immediate', ?6, 0, 0, ?4, ?7, ?7)",
                    params![new_id, library_id, kind, title, status, online_total, now],
                )?;
                last_job_id = new_id;
            }
        }
        Ok(json!({
            "job_id": last_job_id,
            "job_type": job_type,
            "force_all": force_all,
            "online_total": online_total,
            "cleared_capabilities": cleared_assets,
            "status": status
        }))
    }
}
