use crate::{
    db::Database,
    engine::{uuid, Engine},
    models::{AlbumsListParams, JobsParams, SetPolicyParams},
    query_ops::{collect_json, ensure_library, ensure_library_conn, job_progress, resolve_alias, LIBRARY_SCOPE, ONLINE_SQL, SMART_ALBUMS},
};
use anyhow::{anyhow, Result};
use rusqlite::{params, OptionalExtension};
use serde_json::{json, Value};

impl Engine {
    pub fn albums(&self, p: AlbumsListParams) -> Result<Value> {
        self.with_read_conn(|conn| {
            ensure_library_conn(conn, &p.library_id)?;

            // 1. 单次聚合扫描完成 6 个核心 logical_assets 智能相簿计数，避免 6 轮重复全表扫描
            let core_sql = format!(
                "SELECT
                    COALESCE(SUM(CASE WHEN a.media_kind IN ('photo', 'live_photo') THEN 1 ELSE 0 END), 0),
                    COALESCE(SUM(CASE WHEN a.media_kind = 'video' THEN 1 ELSE 0 END), 0), COUNT(*),
                    COALESCE(SUM(CASE WHEN a.ai_provenance_kind IN ('camera_original', 'c2pa_verified') THEN 1 ELSE 0 END), 0),
                    COALESCE(SUM(CASE WHEN a.ai_provenance_kind IN ('ai_generated', 'ai_assisted') THEN 1 ELSE 0 END), 0),
                    COALESCE(SUM(CASE WHEN a.is_favorite = 1 THEN 1 ELSE 0 END), 0)
                 FROM logical_assets a WHERE a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE} AND {ONLINE_SQL}"
            );
            let (c_photos, c_videos, c_recent, c_cam, c_ai, c_fav): (i64, i64, i64, i64, i64, i64) =
                conn.query_row(&core_sql, [&p.library_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?)))?;

            // 2. 利用覆盖索引单次聚合完成信号类统计（重复/模糊/票据证件/待检私密/OCR/离线）
            let has_fp: i64 = conn
                .query_row("SELECT EXISTS(SELECT 1 FROM analysis_media_fingerprints WHERE library_id = ?1 LIMIT 1)", [&p.library_id], |r| r.get(0))
                .unwrap_or(0);
            let (c_dup, c_blur): (i64, i64) = if has_fp == 1 {
                conn.query_row(
                    &format!("SELECT COALESCE(SUM(CASE WHEN fp.dup_group_id IS NOT NULL THEN 1 ELSE 0 END), 0),
                                     COALESCE(SUM(CASE WHEN fp.is_blurry = 1 THEN 1 ELSE 0 END), 0)
                              FROM analysis_media_fingerprints fp JOIN logical_assets a ON a.asset_id = fp.asset_id
                              WHERE a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE} AND {ONLINE_SQL}"),
                    [&p.library_id], |r| Ok((r.get(0)?, r.get(1)?)),
                )?
            } else {
                let count_pred = |pred: &str| -> Result<i64> {
                    Ok(conn.query_row(
                        &format!("SELECT COUNT(*) FROM logical_assets a WHERE a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE} AND {ONLINE_SQL} AND ({pred})"),
                        [&p.library_id], |r| r.get(0),
                    )?)
                };
                (count_pred(SMART_ALBUMS[8].3)?, count_pred(SMART_ALBUMS[9].3)?)
            };
            let (c_docs, c_priv): (i64, i64) = conn.query_row(
                &format!("SELECT COALESCE(SUM(CASE WHEN json_extract(s.payload_json, '$.is_document_or_receipt') = 1 THEN 1 ELSE 0 END), 0),
                                 COALESCE(SUM(CASE WHEN json_extract(s.payload_json, '$.suggest_vault') = 1 THEN 1 ELSE 0 END), 0)
                          FROM asset_signals s JOIN logical_assets a ON a.asset_id = s.asset_id
                          WHERE s.extractor_name = 'potags_privacy_guard' AND a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE} AND {ONLINE_SQL}"),
                [&p.library_id], |r| Ok((r.get(0)?, r.get(1)?)),
            )?;
            let c_ocr: i64 = conn.query_row(
                &format!("SELECT COUNT(DISTINCT s.asset_id) FROM asset_signals s JOIN logical_assets a ON a.asset_id = s.asset_id
                          WHERE s.signal_type = 'ocr_text' AND length(trim(coalesce(s.text_summary, ''))) > 0
                            AND a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE} AND {ONLINE_SQL}"),
                [&p.library_id], |r| r.get(0),
            )?;
            let c_offline: i64 = conn.query_row(
                &format!("SELECT COUNT(*) FROM logical_assets a WHERE a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE} AND ({})", SMART_ALBUMS[6].3),
                [&p.library_id], |r| r.get(0),
            )?;
            let counts = [c_photos, c_videos, c_recent, c_cam, c_ai, c_ocr, c_offline, c_fav, c_dup, c_blur, c_docs, c_priv];
            let smart_albums: Vec<Value> = SMART_ALBUMS.iter().zip(counts).map(|((album_id, title, symbol, _), count)| {
                json!({ "album_id": album_id, "title": title, "album_kind": "smart_category", "system_symbol": symbol, "asset_count": count })
            }).collect();
            let user_sql = format!(
                "SELECT a.album_id, a.origin_library_id, a.title, a.album_kind,
                        COUNT(la.asset_id)
                 FROM albums a
                 LEFT JOIN album_assets aa ON aa.album_id = a.album_id
                 LEFT JOIN logical_assets la
                   ON la.asset_id = aa.asset_id AND la.is_deleted = 0 AND la.vault_state = 'none'
                  AND EXISTS (SELECT 1 FROM file_instances fi JOIN watch_roots wr
                              ON wr.root_id = fi.watch_root_id
                              WHERE fi.asset_id = la.asset_id AND wr.is_online = 1)
                 WHERE {LIBRARY_SCOPE}
                 GROUP BY a.album_id, a.origin_library_id, a.title, a.album_kind, a.sort_order
                 ORDER BY a.sort_order ASC, a.title ASC"
            );
            let user_albums = collect_json(conn, &user_sql, [&p.library_id], |r| {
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
        })
    }

    pub fn jobs_status(&self, p: JobsParams) -> Result<Value> {
        self.with_read_conn(|conn| {
            let exists = conn
                .query_row("SELECT 1 FROM libraries WHERE library_id = ?1", [&p.library_id], |_| Ok(()))
                .optional()?
                .is_some();
            if !exists {
                return Err(anyhow!("LIBRARY_NOT_FOUND"));
            }
            let mut jobs = collect_json(
                conn,
                "SELECT job_id, job_type, title, status, schedule_policy, total_items,
                        processed_items, failed_items, current_item_label, updated_at
                 FROM background_jobs WHERE library_id = ?1 ORDER BY created_at DESC, job_id DESC",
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
            let stored_policy: Option<String> = conn
                .query_row(
                    "SELECT policy FROM analysis_library_policy WHERE library_id = ?1",
                    [&p.library_id],
                    |r| r.get(0),
                )
                .optional()?;
            // The library policy is distinct from the state of individual jobs.
            // Otherwise pausing every job disables their individual Resume controls.
            let global_policy = if let Some(pol) = stored_policy {
                pol
            } else if jobs.iter().any(|j| {
                matches!(j["status"].as_str(), Some("queued" | "running"))
                    && j["schedule_policy"] == "immediate"
            }) {
                "immediate".to_string()
            } else {
                "idle_only".to_string()
            };
            crate::job_checkpoints::reconcile_jobs_with_db_truth(conn, &p.library_id, &global_policy, &mut jobs);
            let checkpoints = crate::job_checkpoints::list_checkpoints_json(conn, &p.library_id);
            let mut seen_types = std::collections::HashSet::new();
            let mut progress_sum = 0.0;
            let mut progress_cnt = 0usize;
            for j in &jobs {
                let kind = j["job_type"].as_str().unwrap_or("");
                if seen_types.insert(kind) {
                    progress_sum += job_progress(j);
                    progress_cnt += 1;
                }
            }
            let progress = if progress_cnt == 0 {
                0.0
            } else {
                progress_sum / progress_cnt as f64
            };
            let mut capability_counts = serde_json::Map::new();
            if let Ok(mut stmt) = conn.prepare(
                "SELECT c.capability,
                        COUNT(DISTINCT CASE WHEN c.status = 'done' THEN c.asset_id END),
                        COUNT(DISTINCT CASE WHEN c.status = 'failed' THEN c.asset_id END)
                 FROM analysis_capability_state c
                 WHERE c.asset_id IN (
                     SELECT a.asset_id FROM logical_assets a
                     JOIN file_instances f ON f.asset_id = a.asset_id
                     JOIN watch_roots r ON r.root_id = f.watch_root_id
                     WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
                       AND a.vault_state = 'none' AND a.is_deleted = 0
                 )
                 GROUP BY c.capability",
            ) {
                if let Ok(rows) = stmt.query_map([&p.library_id], |r| {
                    Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?, r.get::<_, i64>(2)?))
                }) {
                    for row in rows.flatten() {
                        capability_counts.insert(row.0, json!({ "done": row.1, "failed": row.2 }));
                    }
                }
            }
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
                "capability_counts": capability_counts,
                "checkpoints": checkpoints,
                "models_status": crate::model_lifecycle::models_status_json(),
                "resource_budget": {
                    "memory_footprint_mb": metrics.process_rss_mb,
                    "on_ac_power": metrics.on_ac_power != 0,
                    "cpu_usage_pct": (metrics.cpu_usage_pct * 10.0).round() / 10.0,
                    "available_memory_pct": (metrics.available_mem_pct * 10.0).round() / 10.0,
                    "auto_tier_label": auto_tier.label()
                },
                "jobs": jobs
            }))
        })
    }

    pub fn set_policy(&self, p: SetPolicyParams) -> Result<Value> {
        let should_unload = {
            let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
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
                    true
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
                    false
                }
                _ => return Err(anyhow!("INVALID_PARAMS")),
            }
        };
        // 释放 DB 写锁后再卸载重型推理会话，避免模型锁阻塞写通道
        if should_unload {
            crate::model_lifecycle::force_unload_all_models();
        }
        Ok(json!({ "applied_policy": p.policy }))
    }

    pub fn set_performance_config(&self, p: Value) -> Result<Value> {
        let prev = crate::model_lifecycle::runtime_performance_config();
        let mut cfg = prev;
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
        if let Some(v) = p.get("enable_yolox").and_then(Value::as_bool) {
            cfg.enable_yolox = v;
        }
        if let Some(v) = p.get("enable_faces").and_then(Value::as_bool) {
            cfg.enable_faces = v;
        }
        if let Some(v) = p.get("enable_siglip2").and_then(Value::as_bool) {
            cfg.enable_siglip2 = v;
        }
        if let Some(v) = p.get("enable_nsfw").and_then(Value::as_bool) {
            cfg.enable_nsfw = v;
        }
        let mut dir_changed = false;
        if let Some(dir_val) = p.get("model_dir").and_then(Value::as_str) {
            let trimmed = dir_val.trim();
            let next_dir = if trimmed.is_empty() {
                None
            } else {
                Some(std::path::PathBuf::from(trimmed))
            };
            dir_changed = crate::model_lifecycle::set_model_dir_override(next_dir);
        }
        let toggles_changed = cfg.enable_yolox != prev.enable_yolox
            || cfg.enable_faces != prev.enable_faces
            || cfg.enable_siglip2 != prev.enable_siglip2
            || cfg.enable_nsfw != prev.enable_nsfw;
        crate::model_lifecycle::update_runtime_performance_config(cfg);
        if dir_changed || toggles_changed {
            let _ = crate::model_lifecycle::force_unload_all_models();
            let db = self.db.lock().unwrap();
            let now = Database::now();
            #[cfg(target_os = "macos")]
            let sem_ready = crate::siglip2::vision_available();
            #[cfg(not(target_os = "macos"))]
            let sem_ready = false;
            if sem_ready {
                let _ = db.conn.execute(
                    "UPDATE background_jobs SET status = 'queued', current_item_label = '模型已就绪 · 等待索引', updated_at = ?1
                     WHERE job_type = 'semantic_embed' AND status = 'paused'
                       AND NOT EXISTS (
                           SELECT 1 FROM analysis_library_policy p
                           WHERE p.library_id = background_jobs.library_id AND p.policy = 'paused'
                       )",
                    [&now],
                );
                // 若初始化启动时无模型尚未建 semantic_embed 行，则为在线库补建语义任务以便自动回补向量
                let _ = db.conn.execute(
                    "INSERT INTO background_jobs(job_id, library_id, job_type, title, status, schedule_policy, total_items, processed_items, failed_items, created_at, updated_at)
                     SELECT 'job-sem-' || substr(l.library_id, 1, 8), l.library_id, 'semantic_embed', 'SigLIP2 开放语义向量',
                            CASE WHEN COALESCE(p.policy, 'idle_only') = 'paused' THEN 'paused' ELSE 'queued' END,
                            CASE WHEN COALESCE(p.policy, 'idle_only') = 'immediate' THEN 'immediate' ELSE 'idle_only' END,
                            (SELECT COUNT(DISTINCT a.asset_id) FROM logical_assets a WHERE a.origin_library_id = l.library_id AND a.is_deleted = 0 AND a.vault_state = 'none'),
                            0, 0, ?1, ?1
                     FROM libraries l
                     LEFT JOIN analysis_library_policy p ON p.library_id = l.library_id
                     WHERE l.merge_state = 'active'
                       AND NOT EXISTS (
                           SELECT 1 FROM background_jobs j WHERE j.library_id = l.library_id AND j.job_type = 'semantic_embed'
                       )",
                    [&now],
                );
            } else {
                let msg = if !cfg.enable_siglip2 {
                    "已关闭 SigLIP2 模型推理开关"
                } else {
                    "未检测到 SigLIP2 模型文件，请在设置中下载"
                };
                let _ = db.conn.execute(
                    "UPDATE background_jobs SET status = 'paused', current_item_label = ?1, updated_at = ?2
                     WHERE job_type = 'semantic_embed' AND status IN ('queued', 'running')",
                    params![msg, now],
                );
            }
        }
        let applied = crate::model_lifecycle::runtime_performance_config();
        Ok(json!({
            "max_memory_mb": applied.max_memory_mb,
            "worker_concurrency": applied.worker_concurrency,
            "idle_threshold_secs": applied.idle_threshold_secs,
            "idle_require_ac_power": applied.idle_require_ac_power,
            "idle_max_cpu_pct": applied.idle_max_cpu_pct,
            "model_ttl_secs": applied.model_ttl_secs,
            "enable_yolox": applied.enable_yolox,
            "enable_faces": applied.enable_faces,
            "enable_siglip2": applied.enable_siglip2,
            "enable_nsfw": applied.enable_nsfw,
            "models_status": crate::model_lifecycle::models_status_json()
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
        let vault_state: String = db
            .conn
            .query_row(
                "SELECT vault_state FROM logical_assets WHERE asset_id = ?1",
                [&asset_id],
                |r| r.get(0),
            )
            .unwrap_or_else(|_| "none".to_string());
        if vault_state == "none" {
            let fts_col = match signal_type {
                "ocr_text" => "ocr_text",
                "ai_provenance" | "c2pa_manifest" => "ai_provenance_text",
                _ => "tags_text",
            };
            if fts_col == "tags_text" {
                let _ = crate::semantic_tags::rebuild_asset_tags_fts(&db.conn, &asset_id);
            } else {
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
            }
        }
        Ok(json!({ "signal_id": id }))
    }
}
