use crate::{
    db::Database,
    engine::{uuid, Engine},
    models::{AlbumsListParams, JobsParams, SetPolicyParams},
    query_ops::{collect_json, ensure_library, job_progress, resolve_alias, LIBRARY_SCOPE, SMART_ALBUMS},
};
use anyhow::{anyhow, Result};
use rusqlite::{params, OptionalExtension};
use serde_json::{json, Value};

impl Engine {
    pub fn albums(&self, p: AlbumsListParams) -> Result<Value> {
        let db = self.db.lock().unwrap();
        ensure_library(&db, &p.library_id)?;

        // 1. 单次聚合扫描完成 6 个核心 logical_assets 智能相簿计数，避免 6 轮重复全表扫描
        let core_sql = format!(
            "SELECT
                COALESCE(SUM(CASE WHEN a.media_kind IN ('photo', 'live_photo') THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN a.media_kind = 'video' THEN 1 ELSE 0 END), 0), COUNT(*),
                COALESCE(SUM(CASE WHEN a.ai_provenance_kind IN ('camera_original', 'c2pa_verified') THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN a.ai_provenance_kind IN ('ai_generated', 'ai_assisted') THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN a.is_favorite = 1 THEN 1 ELSE 0 END), 0)
             FROM logical_assets a WHERE a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE}"
        );
        let (c_photos, c_videos, c_recent, c_cam, c_ai, c_fav): (i64, i64, i64, i64, i64, i64) =
            db.conn.query_row(&core_sql, [&p.library_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?)))?;

        // 2. 利用覆盖索引单次聚合完成信号类统计（重复/模糊/票据证件/待检私密/OCR/离线）
        let has_fp: i64 = db.conn
            .query_row("SELECT EXISTS(SELECT 1 FROM analysis_media_fingerprints WHERE library_id = ?1 LIMIT 1)", [&p.library_id], |r| r.get(0))
            .unwrap_or(0);
        let (c_dup, c_blur): (i64, i64) = if has_fp == 1 {
            db.conn.query_row(
                &format!("SELECT COALESCE(SUM(CASE WHEN fp.dup_group_id IS NOT NULL THEN 1 ELSE 0 END), 0),
                                 COALESCE(SUM(CASE WHEN fp.is_blurry = 1 THEN 1 ELSE 0 END), 0)
                          FROM analysis_media_fingerprints fp JOIN logical_assets a ON a.asset_id = fp.asset_id
                          WHERE a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE}"),
                [&p.library_id], |r| Ok((r.get(0)?, r.get(1)?)),
            )?
        } else {
            let count_pred = |pred: &str| -> Result<i64> {
                Ok(db.conn.query_row(
                    &format!("SELECT COUNT(*) FROM logical_assets a WHERE a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE} AND ({pred})"),
                    [&p.library_id], |r| r.get(0),
                )?)
            };
            (count_pred(SMART_ALBUMS[8].3)?, count_pred(SMART_ALBUMS[9].3)?)
        };
        let (c_docs, c_priv): (i64, i64) = db.conn.query_row(
            &format!("SELECT COALESCE(SUM(CASE WHEN json_extract(s.payload_json, '$.is_document_or_receipt') = 1 THEN 1 ELSE 0 END), 0),
                             COALESCE(SUM(CASE WHEN json_extract(s.payload_json, '$.suggest_vault') = 1 THEN 1 ELSE 0 END), 0)
                      FROM asset_signals s JOIN logical_assets a ON a.asset_id = s.asset_id
                      WHERE s.extractor_name = 'potags_privacy_guard' AND a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE}"),
            [&p.library_id], |r| Ok((r.get(0)?, r.get(1)?)),
        )?;
        let c_ocr: i64 = db.conn.query_row(
            &format!("SELECT COUNT(DISTINCT s.asset_id) FROM asset_signals s JOIN logical_assets a ON a.asset_id = s.asset_id
                      WHERE s.signal_type = 'ocr_text' AND length(trim(coalesce(s.text_summary, ''))) > 0
                        AND a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE}"),
            [&p.library_id], |r| r.get(0),
        )?;
        let c_offline: i64 = db.conn.query_row(
            &format!("SELECT COUNT(*) FROM logical_assets a WHERE a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE} AND ({})", SMART_ALBUMS[6].3),
            [&p.library_id], |r| r.get(0),
        )?;
        let counts = [c_photos, c_videos, c_recent, c_cam, c_ai, c_ocr, c_offline, c_fav, c_dup, c_blur, c_docs, c_priv];
        let smart_albums: Vec<Value> = SMART_ALBUMS.iter().zip(counts).map(|((album_id, title, symbol, _), count)| {
            json!({ "album_id": album_id, "title": title, "album_kind": "smart_category", "system_symbol": symbol, "asset_count": count })
        }).collect();
        let user_sql = format!(
            "SELECT a.album_id, a.origin_library_id, a.title, a.album_kind,
                    (SELECT COUNT(*) FROM album_assets aa
                     JOIN logical_assets la ON la.asset_id = aa.asset_id
                     WHERE aa.album_id = a.album_id AND la.is_deleted = 0 AND la.vault_state = 'none')
             FROM albums a WHERE {LIBRARY_SCOPE} ORDER BY a.sort_order ASC, a.title ASC"
        );
        let user_albums = collect_json(&db.conn, &user_sql, [&p.library_id], |r| {
            Ok(json!({
                "album_id": r.get::<_, String>(0)?,
                "origin_library_id": r.get::<_, String>(1)?,
                "title": r.get::<_, String>(2)?,
                "album_kind": r.get::<_, String>(3)?,
                "system_symbol": "photo.stack",
                "asset_count": r.get::<_, i64>(4)?
            }))
        })?;
        Ok(json!({ "smart_albums": smart_albums, "user_albums": user_albums }))
    }

    pub fn jobs_status(&self, p: JobsParams) -> Result<Value> {
        let db = self.db.lock().unwrap();
        ensure_library(&db, &p.library_id)?;
        let mut jobs = collect_json(
            &db.conn,
            "SELECT job_id, job_type, title, status, schedule_policy, total_items,
                    processed_items, failed_items, current_item_label, updated_at
             FROM background_jobs WHERE library_id = ?1 ORDER BY created_at DESC",
            [&p.library_id],
            |r| {
                Ok(json!({
                    "job_id": r.get::<_, String>(0)?,
                    "job_type": r.get::<_, String>(1)?,
                    "title": r.get::<_, String>(2)?,
                    "status": r.get::<_, String>(3)?,
                    "schedule_policy": r.get::<_, String>(4)?,
                    "total_items": r.get::<_, i64>(5)?,
                    "processed_items": r.get::<_, i64>(6)?,
                    "failed_items": r.get::<_, i64>(7)?,
                    "current_item_label": r.get::<_, Option<String>>(8)?,
                    "updated_at": r.get::<_, String>(9)?
                }))
            },
        )?;
        let stored_policy: Option<String> = db
            .conn
            .query_row(
                "SELECT policy FROM analysis_library_policy WHERE library_id = ?1",
                [&p.library_id],
                |r| r.get(0),
            )
            .optional()?;
        let global_policy = if jobs.iter().any(|j| j["status"] == "paused") {
            "paused".to_string()
        } else if let Some(pol) = stored_policy {
            pol
        } else if jobs.iter().any(|j| {
            matches!(j["status"].as_str(), Some("queued" | "running"))
                && j["schedule_policy"] == "immediate"
        }) {
            "immediate".to_string()
        } else {
            "idle_only".to_string()
        };
        reconcile_jobs_with_db_truth(&db.conn, &p.library_id, &global_policy, &mut jobs);
        let progress = if jobs.is_empty() {
            0.0
        } else {
            jobs.iter().map(job_progress).sum::<f64>() / jobs.len() as f64
        };
        let metrics = crate::model_lifecycle::sample_system_metrics();
        let auto_tier = crate::model_lifecycle::classify_auto_tier(metrics);
        let prefix = match global_policy.as_str() {
            "paused" => "后台已暂停",
            "auto" => auto_tier.label(),
            "immediate" => "全力处理中",
            _ => "后台处理",
        };
        Ok(json!({
            "global_policy": global_policy,
            "overall_progress": progress,
            "active_summary": format!("{prefix} · {}%", (progress * 100.0).round() as i64),
            "resource_budget": {
                "memory_footprint_mb": metrics.process_rss_mb,
                "on_ac_power": metrics.on_ac_power != 0,
                "cpu_usage_pct": (metrics.cpu_usage_pct * 10.0).round() / 10.0,
                "available_memory_pct": (metrics.available_mem_pct * 10.0).round() / 10.0,
                "auto_tier_label": auto_tier.label()
            },
            "jobs": jobs
        }))
    }

    pub fn set_policy(&self, p: SetPolicyParams) -> Result<Value> {
        let db = self.db.lock().unwrap();
        ensure_library(&db, &p.library_id)?;
        let now = Database::now();
        match p.policy.as_str() {
            "paused" => {
                db.conn.execute(
                    "INSERT OR REPLACE INTO analysis_library_policy(library_id, policy, updated_at) VALUES(?1, 'paused', ?2)",
                    params![p.library_id, now],
                )?;
                db.conn.execute(
                    "UPDATE background_jobs SET status = 'paused', updated_at = ?1
                     WHERE library_id = ?2 AND status IN ('queued', 'running')",
                    params![now, p.library_id],
                )?;
                crate::model_lifecycle::force_unload_all_models();
            }
            "idle_only" | "auto" | "immediate" => {
                db.conn.execute(
                    "INSERT OR REPLACE INTO analysis_library_policy(library_id, policy, updated_at) VALUES(?1, ?2, ?3)",
                    params![p.library_id, p.policy, now],
                )?;
                // 兼容历史库 background_jobs 旧 CHECK 约束：若表不接受 'auto' 则在行上落 'idle_only'，以 analysis_library_policy 为准
                let row_policy = if p.policy == "auto" { "idle_only" } else { p.policy.as_str() };
                let _ = db.conn.execute(
                    "UPDATE background_jobs SET schedule_policy = ?1,
                         status = CASE WHEN status = 'paused' THEN 'queued' ELSE status END, updated_at = ?2
                     WHERE library_id = ?3 AND status IN ('queued', 'running', 'paused')",
                    params![row_policy, now, p.library_id],
                )?;
            }
            _ => return Err(anyhow!("INVALID_PARAMS")),
        };
        Ok(json!({ "applied_policy": p.policy }))
    }

    pub fn set_performance_config(&self, p: Value) -> Result<Value> {
        let mut cfg = crate::model_lifecycle::runtime_performance_config();
        if let Some(v) = p.get("max_memory_mb").and_then(Value::as_u64) {
            cfg.max_memory_mb = v;
        }
        if let Some(v) = p.get("worker_concurrency").and_then(Value::as_u64) {
            cfg.worker_concurrency = (v as usize).clamp(1, 8);
        }
        if let Some(v) = p.get("idle_threshold_secs").and_then(Value::as_f64) {
            cfg.idle_threshold_secs = v.clamp(3.0, 3600.0);
        }
        if let Some(v) = p.get("idle_require_ac_power").and_then(Value::as_bool) {
            cfg.idle_require_ac_power = v;
        }
        if let Some(v) = p.get("idle_max_cpu_pct").and_then(Value::as_f64) {
            cfg.idle_max_cpu_pct = v.clamp(15.0, 95.0);
        }
        if let Some(v) = p.get("model_ttl_secs").and_then(Value::as_u64) {
            cfg.model_ttl_secs = v;
        }
        crate::model_lifecycle::update_runtime_performance_config(cfg);
        let applied = crate::model_lifecycle::runtime_performance_config();
        Ok(json!({
            "max_memory_mb": applied.max_memory_mb,
            "worker_concurrency": applied.worker_concurrency,
            "idle_threshold_secs": applied.idle_threshold_secs,
            "idle_require_ac_power": applied.idle_require_ac_power,
            "idle_max_cpu_pct": applied.idle_max_cpu_pct,
            "model_ttl_secs": applied.model_ttl_secs
        }))
    }

    pub fn upsert_signal(&self, p: Value) -> Result<Value> {
        let req_str = |key: &str| -> Result<&str> {
            p.get(key)
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow!("INVALID_PARAMS"))
        };
        let raw_asset_id = req_str("asset_id")?;
        let signal_type = req_str("signal_type")?;
        let extractor_name = req_str("extractor_name")?;
        let extractor_ver = req_str("extractor_version")?;
        if !p.get("payload_json").is_some_and(Value::is_object) {
            return Err(anyhow!("INVALID_PARAMS"));
        }
        let text_summary = p.get("text_summary").and_then(Value::as_str).unwrap_or("");
        let payload = p["payload_json"].to_string();
        let confidence = p.get("confidence").and_then(Value::as_f64);
        let id = format!("signal-{}", uuid());
        let now = Database::now();

        let mut db = self.db.lock().unwrap();
        let asset_id = resolve_alias(&db.conn, raw_asset_id)?;
        let exists = db
            .conn
            .query_row(
                "SELECT 1 FROM logical_assets WHERE asset_id = ?1 AND is_deleted = 0",
                [&asset_id],
                |_| Ok(()),
            )
            .optional()?
            .is_some();
        if !exists {
            return Err(anyhow!("ASSET_NOT_FOUND"));
        }
        let insert_sql = "INSERT OR REPLACE INTO asset_signals(signal_id, asset_id, signal_type,
            extractor_name, extractor_version, confidence, text_summary, payload_json, created_at, updated_at)
            VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?9)";

        if extractor_name == "potags_reanalyze" {
            let tx = db.tx()?;
            if let Some(caps) = p["payload_json"].get("capabilities").and_then(Value::as_array) {
                for cap in caps.iter().filter_map(Value::as_str) {
                    tx.execute(
                        "DELETE FROM analysis_capability_state WHERE asset_id = ?1 AND capability = ?2",
                        params![asset_id, cap],
                    )?;
                }
            } else {
                tx.execute(
                    "DELETE FROM analysis_capability_state WHERE asset_id = ?1",
                    [&asset_id],
                )?;
            }
            tx.execute(
                "DELETE FROM asset_signals WHERE asset_id = ?1 AND extractor_name = 'potags-analysis-v2'",
                [&asset_id],
            )?;
            let lib_id: String = tx.query_row(
                "SELECT origin_library_id FROM logical_assets WHERE asset_id = ?1",
                [&asset_id],
                |r| r.get(0),
            )?;
            tx.execute(
                "UPDATE background_jobs SET status = 'queued', processed_items = 0, updated_at = ?1
                 WHERE library_id = ?2 AND job_type IN ('ocr_extract', 'ai_provenance', 'semantic_embed')
                   AND status = 'completed'",
                params![now, lib_id],
            )?;
            tx.commit()?;
            return Ok(json!({ "signal_id": id }));
        }

        if extractor_name == "potags_privacy_guard" {
            let tx = db.tx()?;
            let guard = crate::privacy_guard::apply_privacy_guard_action(&tx, &asset_id, &p["payload_json"], &now)?;
            tx.commit()?;
            return Ok(json!({ "signal_id": format!("signal-{asset_id}-privacy-guard"), "privacy_guard": guard }));
        }

        if extractor_name == "potags_video_asr" {
            let tx = db.tx()?;
            let video_asr =
                crate::speech_asr::apply_video_asr_signal(&tx, &asset_id, &p["payload_json"], &now)?;
            tx.commit()?;
            return Ok(json!({ "signal_id": format!("signal-{asset_id}-video-asr"), "video_asr": video_asr }));
        }

        if extractor_name == "user_tags" {
            let tx = db.tx()?;
            let user_tags =
                crate::personal_concepts::apply_user_tag_action(&tx, &asset_id, &p["payload_json"], &now)?;
            tx.commit()?;
            return Ok(json!({ "signal_id": format!("signal-{asset_id}-user-tags"), "user_tags": user_tags }));
        }

        if signal_type == "face_summary" && extractor_name == "user_identity_label" {
            let tx = db.tx()?;
            crate::faces::set_face_identity_label(&tx, &asset_id, &p["payload_json"], &now)?;
            tx.execute(
                insert_sql,
                params![
                    id,
                    asset_id,
                    signal_type,
                    extractor_name,
                    extractor_ver,
                    confidence,
                    text_summary,
                    payload,
                    now
                ],
            )?;
            tx.commit()?;
            return Ok(json!({ "signal_id": id }));
        }
        db.conn.execute(
            insert_sql,
            params![
                id,
                asset_id,
                signal_type,
                extractor_name,
                extractor_ver,
                confidence,
                text_summary,
                payload,
                now
            ],
        )?;
        let fts_col = match signal_type {
            "ocr_text" => "ocr_text",
            "ai_provenance" | "c2pa_manifest" => "ai_provenance_text",
            _ => "tags_text",
        };
        let indexed = crate::text_index::tokenize(text_summary);
        let update_sql = format!("UPDATE fts_asset_search SET {fts_col} = ?1 WHERE asset_id = ?2");
        if db.conn.execute(&update_sql, params![indexed, asset_id])? == 0 {
            let (fname, loc): (String, String) = db.conn.query_row(
                "SELECT primary_filename, coalesce(location_label, '') FROM logical_assets WHERE asset_id = ?1",
                [&asset_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )?;
            db.conn.execute(
                "INSERT INTO fts_asset_search(asset_id, primary_filename, location_label, ocr_text, ai_provenance_text, tags_text)
                 VALUES(?1, ?2, ?3, '', '', '')",
                params![
                    asset_id,
                    crate::text_index::tokenize(&fname),
                    crate::text_index::tokenize(&loc)
                ],
            )?;
            db.conn.execute(&update_sql, params![indexed, asset_id])?;
        }
        Ok(json!({ "signal_id": id }))
    }
}

/// 用数据库真实资产与向量状态校准 `background_jobs` 展示值，彻底杜绝“未识别却显示已完成”的假绿勾。
fn reconcile_jobs_with_db_truth(
    conn: &rusqlite::Connection,
    library_id: &str,
    global_policy: &str,
    jobs: &mut [Value],
) {
    let online_total: i64 = conn
        .query_row(
            "SELECT COUNT(DISTINCT a.asset_id)
             FROM logical_assets a
             JOIN file_instances f ON f.asset_id = a.asset_id
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
               AND a.vault_state = 'none' AND a.is_deleted = 0",
            [library_id],
            |r| r.get(0),
        )
        .unwrap_or(0);

    let active_scope = "SELECT DISTINCT a.asset_id
         FROM logical_assets a
         JOIN file_instances f ON f.asset_id = a.asset_id
         JOIN watch_roots r ON r.root_id = f.watch_root_id
         WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
           AND a.vault_state = 'none' AND a.is_deleted = 0";

    if online_total == 0 {
        let has_online_roots: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM watch_roots WHERE library_id = ?1 AND is_online = 1",
                [library_id],
                |r| r.get(0),
            )
            .unwrap_or(0);
        if has_online_roots == 0 {
            for job in jobs.iter_mut() {
                let kind = job["job_type"].as_str().unwrap_or("");
                if matches!(kind, "semantic_embed" | "ocr_extract" | "ai_provenance" | "blake3_hash" | "thumbnail_gen")
                    && job["status"].as_str() == Some("completed")
                {
                    if let Some(obj) = job.as_object_mut() {
                        obj.insert("status".into(), json!("paused"));
                        obj.insert("total_items".into(), json!(0));
                        obj.insert("processed_items".into(), json!(0));
                        obj.insert("current_item_label".into(), json!("暂无在线媒体目录"));
                    }
                }
            }
        }
        return;
    }

    let sem_done: i64 = conn
        .query_row(
            &format!(
                "SELECT COUNT(DISTINCT v.asset_id) FROM analysis_semantic_vectors v
                 WHERE v.model_name = ?2 AND v.asset_id IN ({active_scope})"
            ),
            params![library_id, crate::siglip2::SIGLIP2_MODEL_NAME],
            |r| r.get(0),
        )
        .unwrap_or(0);
    let sem_failed: i64 = conn
        .query_row(
            &format!(
                "SELECT COUNT(DISTINCT c.asset_id) FROM analysis_capability_state c
                 WHERE c.capability IN ('siglip2', 'video_timeline') AND c.status = 'failed'
                   AND c.asset_id IN ({active_scope})"
            ),
            [library_id],
            |r| r.get(0),
        )
        .unwrap_or(0);
    let hash_done: i64 = conn
        .query_row(
            "SELECT COUNT(DISTINCT f.asset_id)
             FROM file_instances f
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             JOIN logical_assets a ON a.asset_id = f.asset_id
             WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
               AND f.hash_state = 'verified' AND a.vault_state = 'none' AND a.is_deleted = 0",
            [library_id],
            |r| r.get(0),
        )
        .unwrap_or(0);
    let thumb_done: i64 = conn
        .query_row(
            &format!(
                "SELECT COUNT(*) FROM logical_assets a
                 WHERE a.asset_id IN ({active_scope}) AND a.thumb_rel_path IS NOT NULL"
            ),
            [library_id],
            |r| r.get(0),
        )
        .unwrap_or(0);
    let core_done: i64 = conn
        .query_row(
            &format!(
                "SELECT COUNT(DISTINCT c.asset_id) FROM analysis_capability_state c
                 WHERE c.capability IN ('core_vision', 'video_timeline') AND c.status = 'done'
                   AND c.asset_id IN ({active_scope})"
            ),
            [library_id],
            |r| r.get(0),
        )
        .unwrap_or(0);
    let core_failed: i64 = conn
        .query_row(
            &format!(
                "SELECT COUNT(DISTINCT c.asset_id) FROM analysis_capability_state c
                 WHERE c.capability IN ('core_vision', 'video_timeline') AND c.status = 'failed'
                   AND c.asset_id IN ({active_scope})"
            ),
            [library_id],
            |r| r.get(0),
        )
        .unwrap_or(0);

    let fallback_active = if global_policy == "paused" { "paused" } else { "queued" };
    for job in jobs.iter_mut() {
        let kind = job["job_type"].as_str().unwrap_or("").to_string();
        let (done, failed) = match kind.as_str() {
            "semantic_embed" => (sem_done, sem_failed),
            "blake3_hash" => (hash_done, job["failed_items"].as_i64().unwrap_or(0)),
            "thumbnail_gen" => (thumb_done, job["failed_items"].as_i64().unwrap_or(0)),
            "ocr_extract" | "ai_provenance" => (core_done, core_failed),
            _ => continue,
        };
        if let Some(obj) = job.as_object_mut() {
            obj.insert("total_items".into(), json!(online_total));
            obj.insert("processed_items".into(), json!(done.min(online_total)));
            obj.insert("failed_items".into(), json!(failed));
            let cur_status = obj.get("status").and_then(Value::as_str).unwrap_or("");
            if cur_status == "completed" && done + failed < online_total {
                obj.insert("status".into(), json!(fallback_active));
            }
        }
    }
}
