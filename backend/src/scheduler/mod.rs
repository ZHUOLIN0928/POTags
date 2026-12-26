mod lanes;

pub(crate) use lanes::reset_scan_resume_throttle;

use crate::{
    db::Database,
    engine::uuid,
    model_lifecycle::runtime_performance_config,
    pipeline::PipelineResult,
    thumbnails, Engine,
};
use anyhow::Result;
use rusqlite::{params, Connection, OptionalExtension, Transaction};
use serde_json::json;
use std::path::PathBuf;

const THUMB_PENDING_BASE: &str = "SELECT a.asset_id, r.abs_path, f.rel_path FROM logical_assets a
    JOIN file_instances f ON f.asset_id = a.asset_id
    JOIN watch_roots r ON r.root_id = f.watch_root_id
    WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
      AND a.vault_state = 'none' AND a.is_deleted = 0 AND a.thumb_rel_path IS NULL";

impl Engine {
    pub fn run_hash_batch(&self, library_id: &str, max: usize) -> Result<usize> {
        let base = "SELECT f.file_id, r.abs_path, f.rel_path FROM file_instances f
            JOIN watch_roots r ON r.root_id = f.watch_root_id
            JOIN logical_assets a ON a.asset_id = f.asset_id
            WHERE f.hash_state = 'pending' AND r.is_online = 1 AND r.library_id = ?1";
        let files = self.with_read_conn(|conn| {
            crate::video_pending::pending_paths_with_priority(
                conn,
                base,
                "f.asset_id",
                "COALESCE(a.captured_at, a.imported_at) DESC, f.byte_size ASC",
                library_id,
                max,
            )
        })?;
        if files.is_empty() {
            return Ok(0);
        }
        let workers = runtime_performance_config().worker_concurrency.clamp(1, 8).min(files.len());
        let computed = run_parallel(&files, workers, |(_, path)| {
            match crate::payload_hash::hash_file_both(path) {
                Ok((h, ph)) => (Ok(h), ph),
                Err(e) => (Err(e), None),
            }
        });
        let mut db = self.db_lock();
        let tx = db.tx()?;
        let now = Database::now();
        let mut promoted_vault = false;
        let mut processed = 0usize;
        for (file_id, (hash, payload)) in computed {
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
                let aid = if role == "primary" && old.starts_with("temp:") {
                    let target = crate::payload_hash::pick_canonical_id(&tx, library_id, &hash, payload.as_ref())?;
                    promoted_vault |= promote_asset_id(&tx, &old, &target, &now)?;
                    target
                } else {
                    old
                };
                if let Some(ref ph) = payload {
                    crate::payload_hash::store_payload_hash(&tx, &file_id, &aid, ph, &now)?;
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
            processed += 1;
        }
        if processed > 0 {
            let _ = crate::video_pending::prune_priority_queue_in_tx(&tx, library_id);
        }
        tx.commit()?;
        if promoted_vault {
            crate::siglip2_vectors::clear_vector_cache();
        }
        Ok(files.len())
    }

    pub fn run_thumbnail_batch(&self, library_id: &str, max: usize) -> Result<usize> {
        let db_path = self.db_path();
        if db_path.as_os_str() == ":memory:" {
            return Ok(0);
        }
        let pending = self.with_read_conn(|conn| {
            crate::video_pending::pending_paths_with_priority(
                conn,
                THUMB_PENDING_BASE,
                "a.asset_id",
                "COALESCE(a.captured_at, a.imported_at) DESC, a.asset_id DESC",
                library_id,
                max,
            )
        })?;
        if pending.is_empty() {
            return Ok(0);
        }
        let workers = runtime_performance_config().worker_concurrency.clamp(1, 8).min(pending.len());
        let results = run_parallel(&pending, workers, |(aid, src)| {
            thumbnails::generate_offline_thumbnail(&db_path, aid, src)
        });
        let processed = results.len();
        let mut db = self.db_lock();
        let tx = db.tx()?;
        let now = Database::now();
        for (asset_id, result) in results {
            let (updated, is_err) = match result {
                Ok(Some((rel, w, h))) => (
                    tx.execute(
                        "UPDATE logical_assets SET thumb_rel_path=?1, thumb_width=?2, thumb_height=?3, updated_at=?4
                         WHERE asset_id=?5 AND is_deleted=0 AND vault_state='none'",
                        params![rel, w as i64, h as i64, now, asset_id],
                    )?,
                    false,
                ),
                Ok(None) => (
                    tx.execute(
                        "UPDATE logical_assets SET thumb_rel_path='', updated_at=?1
                         WHERE asset_id=?2 AND is_deleted=0 AND vault_state='none'",
                        params![now, asset_id],
                    )?,
                    false,
                ),
                Err(err) => {
                    eprintln!("[thumbnail] 生成缩略图失败 asset={asset_id}: {err:#}");
                    if !asset_is_active(&tx, &asset_id)? { continue; }
                    if !crate::scheduler_writers::mark_cap_transient_or_failed(&tx, &asset_id, ("thumbnail_gen", "v1"), &now)? {
                        continue;
                    }
                    (
                        tx.execute(
                            "UPDATE logical_assets SET thumb_rel_path='', updated_at=?1
                             WHERE asset_id=?2 AND is_deleted=0 AND vault_state='none'",
                            params![now, asset_id],
                        )?,
                        true,
                    )
                }
            };
            // 若资产在离线生成缩略图期间已被卸载/删除或由 temp: 升级为 b3:，不再误推进任务进度
            if updated > 0 {
                if !is_err {
                    let _ = tx.execute(
                        "DELETE FROM analysis_capability_state WHERE asset_id=?1 AND capability='thumbnail_gen' AND status='retry_pending'",
                        [&asset_id],
                    );
                }
                advance_job(&tx, library_id, "thumbnail_gen", is_err, &now)?;
            }
        }
        if processed > 0 {
            let _ = crate::video_pending::prune_priority_queue_in_tx(&tx, library_id);
        }
        tx.commit()?;
        Ok(processed)
    }

    pub fn persist_pipeline_result(&self, asset_id: &str, result: &PipelineResult) -> Result<usize> {
        let mut db = self.db_lock();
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
            crate::db::fts_update_column(&tx, asset_id, col, &indexed)?;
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

fn run_parallel<T: Send>(
    items: &[(String, PathBuf)],
    workers: usize,
    f: impl Fn(&(String, PathBuf)) -> T + Sync,
) -> Vec<(String, T)> {
    if workers <= 1 {
        return items.iter().map(|it| (it.0.clone(), f(it))).collect();
    }
    let f_ref = &f;
    std::thread::scope(|scope| {
        items
            .chunks(items.len().div_ceil(workers))
            .map(|chunk| {
                scope.spawn(move || chunk.iter().map(|it| (it.0.clone(), f_ref(it))).collect::<Vec<_>>())
            })
            .collect::<Vec<_>>()
            .into_iter()
            .flat_map(|h| h.join().unwrap_or_default())
            .collect()
    })
}

fn promote_asset_id(tx: &Transaction<'_>, old: &str, canonical: &str, now: &str) -> Result<bool> {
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
        "analysis_capability_state", "analysis_video_segments", "analysis_video_transcripts", "analysis_user_tags", "analysis_vault_entries", "analysis_payload_hashes",
    ] {
        tx.execute(&format!("UPDATE OR IGNORE {table} SET asset_id = ?1 WHERE asset_id = ?2"), params![canonical, old])?;
    }
    tx.execute("UPDATE asset_id_aliases SET canonical_asset_id = ?1 WHERE canonical_asset_id = ?2", params![canonical, old])?;
    tx.execute("UPDATE albums SET cover_asset_id = ?1 WHERE cover_asset_id = ?2", params![canonical, old])?;
    tx.execute("UPDATE analysis_face_prefs SET cover_asset_id = ?1 WHERE cover_asset_id = ?2", params![canonical, old])?;
    crate::db::fts_promote_asset_id(tx, old, canonical, fresh == 1)?;
    let mut vaulted = false;
    if fresh != 1 {
        let changed = tx.execute(
            "UPDATE logical_assets SET vault_state = 'encrypted_vault' WHERE asset_id = ?1
             AND EXISTS (SELECT 1 FROM logical_assets WHERE asset_id = ?2 AND vault_state = 'encrypted_vault')",
            params![canonical, old],
        )?;
        if changed > 0 {
            crate::db::fts_delete_asset(tx, canonical)?;
            vaulted = true;
        }
        for table in [
            "analysis_face_observations", "analysis_face_rejections", "analysis_semantic_vectors",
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
    Ok(vaulted)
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
    let completed = conn.execute(&sql, params![now, library_id, kind])?;
    if completed > 0 {
        let failed_expr = match kind {
            "blake3_hash" => Some("SELECT COUNT(DISTINCT a.asset_id) FROM logical_assets a JOIN file_instances f ON f.asset_id=a.asset_id JOIN watch_roots r ON r.root_id=f.watch_root_id WHERE r.library_id=?1 AND r.is_online=1 AND f.role='primary' AND a.vault_state='none' AND a.is_deleted=0 AND f.hash_state='missing'"),
            "thumbnail_gen" => Some("SELECT COUNT(DISTINCT a.asset_id) FROM logical_assets a JOIN file_instances f ON f.asset_id=a.asset_id JOIN watch_roots r ON r.root_id=f.watch_root_id WHERE r.library_id=?1 AND r.is_online=1 AND f.role='primary' AND a.vault_state='none' AND a.is_deleted=0 AND a.thumb_rel_path=''"),
            "ocr_extract" | "ai_provenance" => Some("SELECT COUNT(DISTINCT c.asset_id) FROM analysis_capability_state c JOIN file_instances f ON f.asset_id=c.asset_id JOIN watch_roots r ON r.root_id=f.watch_root_id JOIN logical_assets a ON a.asset_id=c.asset_id WHERE r.library_id=?1 AND r.is_online=1 AND f.role='primary' AND a.vault_state='none' AND a.is_deleted=0 AND c.capability IN ('core_vision','video_timeline') AND c.status='failed'"),
            "semantic_embed" => Some("SELECT COUNT(DISTINCT c.asset_id) FROM analysis_capability_state c JOIN file_instances f ON f.asset_id=c.asset_id JOIN watch_roots r ON r.root_id=f.watch_root_id JOIN logical_assets a ON a.asset_id=c.asset_id WHERE r.library_id=?1 AND r.is_online=1 AND f.role='primary' AND a.vault_state='none' AND a.is_deleted=0 AND c.capability IN ('siglip2','video_siglip2','video_timeline') AND c.status='failed'"),
            _ => None,
        };
        if let Some(sub) = failed_expr {
            let sync_sql = format!("UPDATE background_jobs SET failed_items=({sub}) WHERE library_id=?1 AND job_type=?2 AND status='completed'");
            let _ = conn.execute(&sync_sql, params![library_id, kind]);
        }
    }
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
