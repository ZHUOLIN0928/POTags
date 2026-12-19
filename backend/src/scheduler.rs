use crate::{
    db::Database,
    engine::uuid,
    model_lifecycle::{
        configured_model_ttl, plan_for_policy, runtime_performance_config, sample_system_metrics,
        unload_idle_models,
    },
    pipeline::PipelineResult,
    scanner, thumbnails, Engine,
};
use std::sync::atomic::{AtomicU64, Ordering};

static SCHED_TICK_SEQ: AtomicU64 = AtomicU64::new(0);
use anyhow::Result;
use rusqlite::{params, Connection, OptionalExtension, Transaction};
use serde_json::json;
use std::path::PathBuf;

const THUMB_PENDING_SQL: &str = "SELECT a.asset_id, r.abs_path, f.rel_path FROM logical_assets a
    JOIN file_instances f ON f.asset_id = a.asset_id
    JOIN watch_roots r ON r.root_id = f.watch_root_id
    WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
      AND a.vault_state = 'none' AND a.is_deleted = 0 AND a.thumb_rel_path IS NULL
    ORDER BY COALESCE(a.captured_at, f.created_at) DESC, f.created_at ASC LIMIT ?2";

impl Engine {
    pub fn run_hash_batch(&self, library_id: &str, max: usize) -> Result<usize> {
        let sql = "SELECT f.file_id, r.abs_path, f.rel_path FROM file_instances f
                   JOIN watch_roots r ON r.root_id = f.watch_root_id
                   WHERE f.hash_state = 'pending' AND r.is_online = 1 AND r.library_id = ?1
                   ORDER BY f.byte_size ASC, f.created_at ASC LIMIT ?2";
        let files = self.with_read_conn(|conn| pending_asset_paths(conn, sql, library_id, max))?;
        if files.is_empty() {
            return Ok(0);
        }
        let workers = runtime_performance_config().worker_concurrency.clamp(1, 8).min(files.len());
        let computed: Vec<(String, Result<String>)> = if workers <= 1 {
            files
                .iter()
                .map(|(fid, path)| (fid.clone(), scanner::full_blake3(path)))
                .collect()
        } else {
            let chunk_len = files.len().div_ceil(workers);
            std::thread::scope(|scope| {
                let handles: Vec<_> = files
                    .chunks(chunk_len)
                    .map(|chunk| {
                        scope.spawn(move || {
                            chunk
                                .iter()
                                .map(|(fid, path)| (fid.clone(), scanner::full_blake3(path)))
                                .collect::<Vec<_>>()
                        })
                    })
                    .collect();
                handles
                    .into_iter()
                    .flat_map(|h| h.join().unwrap_or_default())
                    .collect()
            })
        };
        let mut db = self.db.lock().unwrap();
        let tx = db.tx()?;
        let now = Database::now();
        for (file_id, hash) in computed {
            let Some((old, role)) = tx
                .query_row(
                    "SELECT asset_id, role FROM file_instances WHERE file_id = ?1 AND hash_state = 'pending'",
                    [&file_id],
                    |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)),
                )
                .optional()?
            else {
                continue;
            };
            let failed = if let Ok(hash) = hash {
                if role == "primary" && old.starts_with("temp:") {
                    promote_asset_id(&tx, &old, &format!("b3:{hash}"), &now)?;
                }
                tx.execute(
                    "UPDATE file_instances SET blake3_hash = ?1, hash_state = 'verified', last_verified_at = ?2 WHERE file_id = ?3",
                    params![hash, now, file_id],
                )?;
                false
            } else {
                tx.execute(
                    "UPDATE file_instances SET hash_state = 'missing' WHERE file_id = ?1",
                    [&file_id],
                )?;
                true
            };
            if role == "primary" {
                advance_job(&tx, library_id, "blake3_hash", failed, &now)?;
            }
        }
        tx.commit()?;
        Ok(files.len())
    }

    pub fn run_thumbnail_batch(&self, library_id: &str, max: usize) -> Result<usize> {
        let db_path = self.db_path();
        if db_path.as_os_str() == ":memory:" {
            return Ok(0);
        }
        let pending = self.with_read_conn(|conn| pending_asset_paths(conn, THUMB_PENDING_SQL, library_id, max))?;
        if pending.is_empty() {
            return Ok(0);
        }
        let workers = runtime_performance_config().worker_concurrency.clamp(1, 8).min(pending.len());
        let results: Vec<(String, Result<Option<(String, u32, u32)>>)> = if workers <= 1 {
            pending
                .iter()
                .map(|(aid, src)| (aid.clone(), thumbnails::generate_offline_thumbnail(&db_path, aid, src)))
                .collect()
        } else {
            let chunk_len = pending.len().div_ceil(workers);
            std::thread::scope(|scope| {
                let handles: Vec<_> = pending
                    .chunks(chunk_len)
                    .map(|chunk| {
                        let db_ref = &db_path;
                        scope.spawn(move || {
                            chunk
                                .iter()
                                .map(|(aid, src)| {
                                    (aid.clone(), thumbnails::generate_offline_thumbnail(db_ref, aid, src))
                                })
                                .collect::<Vec<_>>()
                        })
                    })
                    .collect();
                handles
                    .into_iter()
                    .flat_map(|h| h.join().unwrap_or_default())
                    .collect()
            })
        };
        let processed = results.len();
        let mut db = self.db.lock().unwrap();
        let tx = db.tx()?;
        let now = Database::now();
        for (asset_id, result) in results {
            let is_err = result.is_err();
            let updated = match result {
                Ok(Some((rel_path, width, height))) => tx.execute(
                    "UPDATE logical_assets
                     SET thumb_rel_path = ?1, thumb_width = ?2, thumb_height = ?3, updated_at = ?4
                     WHERE asset_id = ?5 AND is_deleted = 0 AND vault_state = 'none'",
                    params![rel_path, width as i64, height as i64, now, asset_id],
                )?,
                Ok(None) | Err(_) => tx.execute(
                    "UPDATE logical_assets SET thumb_rel_path = '', updated_at = ?1
                     WHERE asset_id = ?2 AND is_deleted = 0 AND vault_state = 'none'",
                    params![now, asset_id],
                )?,
            };
            // 若资产在离线生成缩略图期间已被卸载/删除或由 temp: 升级为 b3:，不再误推进任务进度
            if updated > 0 {
                advance_job(&tx, library_id, "thumbnail_gen", is_err, &now)?;
            }
        }
        tx.commit()?;
        Ok(processed)
    }

    /// 供测试与前台显式触发：无视空闲窗口，直接执行一轮完整调度。
    pub fn run_scheduler_once(&self) -> Result<usize> {
        Ok(self.run_scheduler_inner(true)?.0)
    }

    /// 供 `potagsd` 后台常驻循环调用：严格遵守 4 档策略（`paused` / `idle_only` / `auto` / `immediate`）与自适应节流。
    pub fn run_scheduler_background_tick(&self) -> Result<usize> {
        Ok(self.run_scheduler_background_tick_adaptive()?.0)
    }

    pub fn run_scheduler_background_tick_adaptive(&self) -> Result<(usize, u64)> {
        // 模型是否闲置与全库是否有任务无关：大量缩略图、哈希或失败重试
        // 不应让早已不用的推理会话永久驻留。
        let result = self.run_scheduler_inner(false);
        if let Some(ttl) = configured_model_ttl() {
            unload_idle_models(ttl);
        }
        result
    }

    fn run_scheduler_inner(&self, ignore_idle_gate: bool) -> Result<(usize, u64)> {
        let libs: Vec<(String, String)> = self.with_read_conn(|conn| {
            let mut stmt = conn.prepare(
                "SELECT l.library_id,
                        COALESCE(
                            (SELECT p.policy FROM analysis_library_policy p WHERE p.library_id = l.library_id),
                            CASE WHEN EXISTS(
                                SELECT 1 FROM background_jobs j
                                WHERE j.library_id = l.library_id
                                  AND j.status IN ('queued', 'running')
                                  AND j.schedule_policy = 'immediate'
                            ) THEN 'immediate' ELSE 'idle_only' END
                        ) AS effective_policy
                 FROM libraries l
                 WHERE l.merge_state = 'active'
                 ORDER BY CASE effective_policy WHEN 'immediate' THEN 0 WHEN 'auto' THEN 1 ELSE 2 END,
                          l.library_id",
            )?;
            let rows = stmt.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)))?;
            Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
        })?;

        // 每次调度巡检先尝试续跑因退出/断连中断的扫盘断点
        let _ = crate::job_checkpoints::resume_interrupted_scans(self);

        let metrics = sample_system_metrics();
        let tick_seq = SCHED_TICK_SEQ.fetch_add(1, Ordering::Relaxed);
        let mut processed = 0usize;
        let mut min_sleep_ms: Option<u64> = None;
        let mut relieved = false;

        for (id, policy) in libs {
            if policy == "paused" {
                continue;
            }
            let paused_types: std::collections::HashSet<String> = self.with_read_conn(|conn| {
                let mut stmt = conn.prepare(
                    "SELECT DISTINCT job_type FROM background_jobs WHERE library_id = ?1 AND status = 'paused'",
                )?;
                let rows = stmt
                    .query_map([&id], |r| r.get::<_, String>(0))?
                    .collect::<rusqlite::Result<std::collections::HashSet<_>>>()?;
                Ok(rows)
            })?;
            let plan = plan_for_policy(&policy, metrics, tick_seq, ignore_idle_gate);
            min_sleep_ms = Some(min_sleep_ms.map_or(plan.sleep_ms, |ms| ms.min(plan.sleep_ms)));
            if plan.relieve_memory && !relieved {
                unload_idle_models(std::time::Duration::from_secs(10));
                relieved = true;
            }
            if plan.hash_batch > 0 && !paused_types.contains("blake3_hash") {
                processed += self.run_hash_batch(&id, plan.hash_batch)?;
            }
            if plan.thumb_batch > 0 && !paused_types.contains("thumbnail_gen") {
                processed += self.run_thumbnail_batch(&id, plan.thumb_batch)?;
            }

            if plan.image_batch > 0 {
                #[cfg(target_os = "macos")]
                {
                    processed += self.run_image_analysis_batch_filtered(&id, plan.image_batch, &paused_types)?;
                }
                #[cfg(not(target_os = "macos"))]
                {
                    processed += self.run_image_analysis_batch(&id, plan.image_batch)?;
                }
            }
            #[cfg(target_os = "macos")]
            if plan.video_batch > 0 && !(paused_types.contains("ocr_extract") && paused_types.contains("semantic_embed")) {
                processed += self.run_video_analysis_batch(&id, plan.video_batch)?;
            }

            // 空闲态先通过 WAL 读池确认是否存在待收敛的 queued/running 任务，彻底避免空转时抢占全局写锁
            let has_active_jobs = self
                .with_read_conn(|conn| {
                    Ok(conn
                        .query_row(
                            "SELECT EXISTS(SELECT 1 FROM background_jobs WHERE library_id = ?1 AND status IN ('queued', 'running'))",
                            [&id],
                            |r| r.get::<_, i64>(0),
                        )
                        .unwrap_or(0)
                        != 0)
                })
                .unwrap_or(true);
            if has_active_jobs {
                let db = self.db.lock().unwrap();
                let now = Database::now();
                complete_job_if_empty(
                    &db.conn,
                    &id,
                    "blake3_hash",
                    "SELECT 1 FROM file_instances f JOIN watch_roots r ON r.root_id = f.watch_root_id WHERE r.library_id = ?2 AND f.hash_state = 'pending'",
                    &now,
                )?;
                if db.path.as_os_str() != ":memory:" {
                    complete_job_if_empty(
                        &db.conn,
                        &id,
                        "thumbnail_gen",
                        "SELECT 1 FROM logical_assets a JOIN file_instances f ON f.asset_id = a.asset_id JOIN watch_roots r ON r.root_id = f.watch_root_id WHERE r.library_id = ?2 AND r.is_online = 1 AND f.role = 'primary' AND a.vault_state = 'none' AND a.is_deleted = 0 AND a.thumb_rel_path IS NULL",
                        &now,
                    )?;
                }
                #[cfg(target_os = "macos")]
                crate::scheduler_analysis::complete_analysis_jobs_if_empty(&db.conn, &id, &now)?;
            }
        }
        Ok((processed, min_sleep_ms.unwrap_or(1000)))
    }

    pub fn persist_pipeline_result(&self, asset_id: &str, result: &PipelineResult) -> Result<usize> {
        let mut db = self.db.lock().unwrap();
        let tx = db.tx()?;
        if !asset_is_active(&tx, asset_id)? {
            return Ok(0);
        }
        let now = Database::now();
        let source_name = result
            .source_path
            .file_name()
            .and_then(|x| x.to_str())
            .unwrap_or("");
        for region in &result.regions {
            let payload = json!({
                "region": region.rect,
                "label": region.label,
                "confidence": region.confidence,
                "source_path": source_name
            });
            upsert_signal(
                &tx,
                &format!("signal-{}", uuid()),
                asset_id,
                &region.signal_type,
                "potags-analysis-pipeline",
                "0.1",
                Some(region.confidence),
                region.text_summary.as_deref(),
                &payload.to_string(),
                &now,
            )?;
            let col = match region.signal_type.as_str() {
                "ocr_text" => "ocr_text",
                "ai_provenance" | "c2pa_manifest" => "ai_provenance_text",
                _ => "tags_text",
            };
            let indexed = crate::text_index::tokenize(region.text_summary.as_deref().unwrap_or(""));
            tx.execute(
                &format!("UPDATE fts_asset_search SET {col} = ?1 WHERE asset_id = ?2"),
                params![indexed, asset_id],
            )?;
        }
        tx.commit()?;
        Ok(result.regions.len())
    }
}

pub(crate) fn asset_is_active(tx: &Transaction<'_>, asset_id: &str) -> Result<bool> {
    Ok(tx.query_row(
        "SELECT EXISTS(SELECT 1 FROM logical_assets WHERE asset_id = ?1 AND is_deleted = 0 AND vault_state = 'none')",
        [asset_id],
        |r| r.get(0),
    )?)
}

pub(crate) fn pending_asset_paths(
    conn: &Connection,
    sql: &str,
    library_id: &str,
    max: usize,
) -> Result<Vec<(String, PathBuf)>> {
    let mut stmt = conn.prepare(sql)?;
    let rows = stmt.query_map(params![library_id, max as i64], |r| {
        Ok((
            r.get::<_, String>(0)?,
            PathBuf::from(r.get::<_, String>(1)?).join(r.get::<_, String>(2)?),
        ))
    })?;
    Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
}

fn promote_asset_id(tx: &Transaction<'_>, old: &str, canonical: &str, now: &str) -> Result<()> {
    tx.execute_batch("PRAGMA defer_foreign_keys = ON")?;
    let fresh = tx.execute(
        "UPDATE OR IGNORE logical_assets SET asset_id = ?1 WHERE asset_id = ?2",
        params![canonical, old],
    )?;
    tx.execute(
        "UPDATE file_instances SET asset_id = ?1 WHERE asset_id = ?2",
        params![canonical, old],
    )?;
        for table in [
            "asset_signals", "album_assets", "analysis_face_observations", "analysis_face_rejections",
            "analysis_semantic_vectors", "analysis_media_fingerprints",
            "analysis_capability_state", "analysis_video_segments", "analysis_video_transcripts", "analysis_user_tags", "analysis_vault_entries",
        ] {
            tx.execute(&format!("UPDATE OR IGNORE {table} SET asset_id = ?1 WHERE asset_id = ?2"), params![canonical, old])?;
        }
        tx.execute("UPDATE asset_id_aliases SET canonical_asset_id = ?1 WHERE canonical_asset_id = ?2", params![canonical, old])?;
        tx.execute("UPDATE albums SET cover_asset_id = ?1 WHERE cover_asset_id = ?2", params![canonical, old])?;
        tx.execute("UPDATE analysis_face_prefs SET cover_asset_id = ?1 WHERE cover_asset_id = ?2", params![canonical, old])?;
        if fresh == 1 {
            tx.execute("UPDATE fts_asset_search SET asset_id = ?1 WHERE asset_id = ?2", params![canonical, old])?;
        } else {
            tx.execute(
                "UPDATE logical_assets SET vault_state = 'encrypted_vault' WHERE asset_id = ?1
                 AND EXISTS (SELECT 1 FROM logical_assets WHERE asset_id = ?2 AND vault_state = 'encrypted_vault')",
                params![canonical, old],
            )?;
            for table in [
                "fts_asset_search", "analysis_face_observations", "analysis_face_rejections", "analysis_semantic_vectors",
                "analysis_media_fingerprints", "analysis_capability_state",
                "analysis_video_segments", "analysis_video_transcripts", "analysis_user_tags", "logical_assets",
            ] {
                tx.execute(&format!("DELETE FROM {table} WHERE asset_id = ?1"), [old])?;
            }
        }
    tx.execute(
        "INSERT OR REPLACE INTO asset_id_aliases VALUES(?1, ?2, 'blake3_promotion', ?3)",
        params![old, canonical, now],
    )?;
    Ok(())
}

pub(crate) fn advance_job(
    tx: &Transaction<'_>,
    library_id: &str,
    kind: &str,
    failed: bool,
    now: &str,
) -> Result<()> {
    // 绝不在扫盘尚未结束时提前把任务置为 completed，由 complete_job_if_empty 校验真实底表后统一收敛
    tx.execute(
        "UPDATE background_jobs
         SET processed_items = MIN(total_items, processed_items + 1),
             failed_items = failed_items + ?3,
             status = 'running',
             updated_at = ?1
         WHERE job_id = (
             SELECT job_id FROM background_jobs
             WHERE library_id = ?2 AND job_type = ?4 AND status IN ('queued', 'running')
             ORDER BY created_at LIMIT 1
         )",
        params![now, library_id, i64::from(failed), kind],
    )?;
    Ok(())
}

pub(crate) fn can_complete_library_jobs(conn: &Connection, library_id: &str) -> Result<bool> {
    let has_online_root: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM watch_roots WHERE library_id = ?1 AND is_online = 1)",
            [library_id],
            |r| r.get::<_, i64>(0),
        )
        .unwrap_or(0)
        != 0;
    if !has_online_root {
        return Ok(false);
    }
    let scanning: bool = conn
        .query_row(
            "SELECT EXISTS(
                 SELECT 1 FROM background_jobs
                 WHERE library_id = ?1 AND job_type = 'quick_scan' AND status IN ('running', 'queued')
             )",
            [library_id],
            |r| r.get::<_, i64>(0),
        )
        .unwrap_or(0)
        != 0;
    Ok(!scanning)
}

pub(crate) fn complete_job_if_empty(
    conn: &Connection,
    library_id: &str,
    kind: &str,
    pending_subquery: &str,
    now: &str,
) -> Result<()> {
    let has_active_job: bool = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM background_jobs
                           WHERE library_id = ?1 AND job_type = ?2 AND status IN ('running', 'queued'))",
            params![library_id, kind],
            |r| r.get::<_, i64>(0),
        )
        .unwrap_or(0)
        != 0;
    if !has_active_job || !can_complete_library_jobs(conn, library_id)? {
        return Ok(());
    }
    let sql = format!(
        "UPDATE background_jobs SET status = 'completed', processed_items = total_items, updated_at = ?1
         WHERE library_id = ?2 AND job_type = ?3 AND status IN ('running', 'queued')
           AND NOT EXISTS ({pending_subquery})"
    );
    conn.execute(&sql, params![now, library_id, kind])?;
    Ok(())
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn upsert_signal(
    tx: &Transaction<'_>,
    id: &str,
    asset_id: &str,
    kind: &str,
    extractor: &str,
    ver: &str,
    conf: Option<f32>,
    summary: Option<&str>,
    payload: &str,
    now: &str,
) -> Result<()> {
    tx.execute(
        "INSERT OR REPLACE INTO asset_signals(
            signal_id, asset_id, signal_type, extractor_name, extractor_version,
            confidence, text_summary, payload_json, created_at, updated_at
         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?9)",
        params![id, asset_id, kind, extractor, ver, conf, summary, payload, now],
    )?;
    Ok(())
}
