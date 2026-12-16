use crate::db::Database;
use crate::engine::Engine;
use anyhow::Result;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::HashMap;
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

#[derive(Debug, Clone, Copy)]
struct DbTruthSnapshot {
    online_total: i64,
    has_online_roots: i64,
    sem_done: i64,
    sem_failed: i64,
    hash_done: i64,
    thumb_done: i64,
    core_done: i64,
    core_failed: i64,
}

struct CachedTruth {
    signature: String,
    cached_at: Instant,
    snapshot: DbTruthSnapshot,
}

static TRUTH_CACHE: OnceLock<Mutex<HashMap<(String, String), CachedTruth>>> = OnceLock::new();
const TRUTH_CACHE_TTL: Duration = Duration::from_millis(1500);

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JobCheckpoint {
    pub library_id: String,
    pub job_type: String,
    pub phase: String,
    pub cursor_json: String,
    pub processed_items: i64,
    pub total_items: i64,
    pub updated_at: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ScanCheckpointCursor {
    pub root_id: String,
    pub abs_path: String,
    pub scan_job_id: String,
    pub remaining_dirs: Vec<String>,
}

pub fn save_checkpoint(
    conn: &Connection,
    library_id: &str,
    job_type: &str,
    phase: &str,
    cursor_json: &str,
    processed_items: i64,
    total_items: i64,
) -> Result<()> {
    let now = Database::now();
    conn.execute(
        "INSERT OR REPLACE INTO job_checkpoints(
            library_id, job_type, phase, cursor_json, processed_items, total_items, updated_at
         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        params![
            library_id,
            job_type,
            phase,
            cursor_json,
            processed_items,
            total_items,
            now
        ],
    )?;
    Ok(())
}

pub fn load_checkpoint(
    conn: &Connection,
    library_id: &str,
    job_type: &str,
) -> Result<Option<JobCheckpoint>> {
    conn.query_row(
        "SELECT library_id, ?2, phase, cursor_json, processed_items, total_items, updated_at
         FROM job_checkpoints WHERE library_id = ?1
           AND (job_type = ?2 OR (?2 = 'quick_scan' AND job_type GLOB 'quick_scan:*'))
         ORDER BY updated_at DESC, job_type LIMIT 1",
        params![library_id, job_type],
        |r| {
            Ok(JobCheckpoint {
                library_id: r.get(0)?,
                job_type: r.get(1)?,
                phase: r.get(2)?,
                cursor_json: r.get(3)?,
                processed_items: r.get(4)?,
                total_items: r.get(5)?,
                updated_at: r.get(6)?,
            })
        },
    )
    .optional()
    .map_err(Into::into)
}

pub fn clear_checkpoint(conn: &Connection, library_id: &str, job_type: &str) -> Result<()> {
    conn.execute(
        "DELETE FROM job_checkpoints WHERE library_id = ?1
           AND (job_type = ?2 OR (?2 = 'quick_scan' AND job_type GLOB 'quick_scan:*'))",
        params![library_id, job_type],
    )?;
    Ok(())
}

// Keep the existing checkpoint schema, but key new scan cursors by job ID.
// A library may have several roots, so a shared quick_scan slot is not safe.
pub(crate) fn save_scan_checkpoint(
    tx: &rusqlite::Transaction<'_>,
    library_id: &str,
    phase: &str,
    cursor: &ScanCheckpointCursor,
    processed_items: i64,
    total_items: i64,
) -> Result<()> {
    clear_scan_checkpoint(tx, library_id, &cursor.scan_job_id)?;
    save_checkpoint(
        tx,
        library_id,
        &format!("quick_scan:{}", cursor.scan_job_id),
        phase,
        &serde_json::to_string(cursor)?,
        processed_items,
        total_items,
    )
}

pub(crate) fn clear_scan_checkpoint(
    tx: &rusqlite::Transaction<'_>,
    library_id: &str,
    job_id: &str,
) -> Result<()> {
    tx.execute(
        "DELETE FROM job_checkpoints WHERE library_id = ?1 AND
           (job_type = 'quick_scan:' || ?2 OR (job_type = 'quick_scan' AND
            CASE WHEN json_valid(cursor_json) THEN json_extract(cursor_json, '$.scan_job_id') END = ?2))",
        params![library_id, job_id],
    )?;
    Ok(())
}

pub(crate) fn cancel_scans_for_detached_root(
    tx: &rusqlite::Transaction<'_>,
    library_id: &str,
    root_id: &str,
) -> Result<()> {
    let job_ids = {
        let mut stmt = tx.prepare(
            "SELECT DISTINCT j.job_id FROM job_checkpoints c
             JOIN background_jobs j ON j.library_id = c.library_id AND j.job_type = 'quick_scan'
                 AND c.job_type IN ('quick_scan', 'quick_scan:' || j.job_id)
             JOIN watch_roots r ON r.library_id = j.library_id AND r.root_id = ?2
             WHERE c.library_id = ?1 AND CASE WHEN json_valid(c.cursor_json) THEN
                 json_extract(c.cursor_json, '$.scan_job_id') = j.job_id
                 AND json_extract(c.cursor_json, '$.root_id') = r.root_id
                 AND json_extract(c.cursor_json, '$.abs_path') = r.abs_path END",
        )?;
        let rows = stmt.query_map(params![library_id, root_id], |r| r.get::<_, String>(0))?;
        rows.collect::<rusqlite::Result<Vec<_>>>()?
    };
    let now = Database::now();
    for job_id in job_ids {
        tx.execute(
            "UPDATE background_jobs SET status = 'completed', failed_items = 0, error_message = NULL,
                current_item_label = '目录已解绑，扫描终止', updated_at = ?1
             WHERE job_id = ?2 AND library_id = ?3
               AND job_type = 'quick_scan' AND status IN ('queued', 'running', 'paused', 'failed')",
            params![now, job_id, library_id],
        )?;
        clear_scan_checkpoint(tx, library_id, &job_id)?;
    }
    Ok(())
}

pub fn list_checkpoints_json(conn: &Connection, library_id: &str) -> Vec<Value> {
    let Ok(mut stmt) = conn.prepare(
        "SELECT job_type, phase, processed_items, total_items, updated_at
         FROM job_checkpoints WHERE library_id = ?1 ORDER BY updated_at DESC",
    ) else {
        return Vec::new();
    };
    let Ok(rows) = stmt.query_map([library_id], |r| {
        Ok(json!({
            "job_type": r.get::<_, String>(0)?,
            "phase": r.get::<_, String>(1)?,
            "processed_items": r.get::<_, i64>(2)?,
            "total_items": r.get::<_, i64>(3)?,
            "updated_at": r.get::<_, String>(4)?,
        }))
    }) else {
        return Vec::new();
    };
    rows.flatten().collect()
}

/// 恢复因应用退出或异常中断而尚未扫完的 `quick_scan` 断点目录队列。
pub fn resume_interrupted_scans(engine: &Engine) -> usize {
    let pending: Vec<(String, ScanCheckpointCursor)> = engine
        .with_read_conn(|conn| {
            let mut stmt = conn.prepare(
                "SELECT c.library_id, c.cursor_json
                 FROM job_checkpoints c
                 JOIN libraries l ON l.library_id = c.library_id
                 JOIN background_jobs j ON j.library_id = c.library_id AND j.job_type = 'quick_scan'
                      AND j.job_id = CASE WHEN json_valid(c.cursor_json) THEN json_extract(c.cursor_json, '$.scan_job_id') END
                 LEFT JOIN analysis_library_policy p ON p.library_id = c.library_id
                 WHERE c.job_type IN ('quick_scan', 'quick_scan:' || j.job_id) AND c.phase = 'scanning' AND l.merge_state = 'active'
                   AND j.status IN ('queued', 'running') AND COALESCE(p.policy, '') != 'paused'",
            )?;
            let rows = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?;
            Ok(rows
                .flatten()
                .filter_map(|(lib_id, raw)| {
                    serde_json::from_str::<ScanCheckpointCursor>(&raw)
                        .ok()
                        .map(|cur| (lib_id, cur))
                })
                .collect())
        })
        .unwrap_or_default();

    let mut resumed = 0usize;
    for (lib_id, cursor) in pending {
        if engine.resume_scan_from_checkpoint(&lib_id, cursor).unwrap_or(false) {
            resumed += 1;
        }
    }
    resumed
}

/// 检查与断点对应的真实任务、资源库及挂载目录。读盘前与写事务内各检查一次，
/// 避免处理期间的暂停、换盘或解绑被较晚返回的批次覆盖。
pub(crate) fn scan_can_resume(
    conn: &Connection,
    library_id: &str,
    cursor: &ScanCheckpointCursor,
    identity: &str,
) -> Result<bool> {
    Ok(conn.query_row(
        "SELECT EXISTS(
            SELECT 1 FROM background_jobs j
            JOIN libraries l USING(library_id)
            JOIN watch_roots r ON r.library_id = j.library_id AND r.root_id = ?3
            LEFT JOIN scan_roots s ON s.root_id = r.root_id
            LEFT JOIN analysis_library_policy p ON p.library_id = j.library_id
            JOIN job_checkpoints c ON c.library_id = j.library_id
               AND c.job_type IN ('quick_scan', 'quick_scan:' || j.job_id)
            WHERE j.library_id = ?1 AND j.job_id = ?2 AND j.job_type = 'quick_scan'
              AND l.merge_state = 'active' AND COALESCE(p.policy, '') != 'paused'
              AND j.status IN ('queued', 'running') AND c.phase = 'scanning'
              AND r.abs_path = ?4 AND r.is_online = 1 AND (s.identity IS NULL OR s.identity = ?5)
              AND CASE WHEN json_valid(c.cursor_json) THEN
                   json_extract(c.cursor_json, '$.scan_job_id') = j.job_id
                   AND json_extract(c.cursor_json, '$.root_id') = r.root_id
                   AND json_extract(c.cursor_json, '$.abs_path') = r.abs_path END
        )",
        params![library_id, cursor.scan_job_id, cursor.root_id, cursor.abs_path, identity],
        |r| r.get(0),
    )?)
}

/// 只加载对应扫描任务的断点；兼容单个旧版 quick_scan 游标。
pub(crate) fn retry_scan(
    tx: &rusqlite::Transaction<'_>,
    library_id: &str,
    job_id: &str,
    status: &str,
    now: &str,
) -> Result<()> {
    let (checkpoint_key, cursor_json): (String, String) = tx
        .query_row(
            "SELECT job_type, cursor_json FROM job_checkpoints
             WHERE library_id = ?1 AND job_type IN ('quick_scan', 'quick_scan:' || ?2)
               AND phase IN ('failed', 'scanning')
               AND CASE WHEN json_valid(cursor_json)
                   THEN json_extract(cursor_json, '$.scan_job_id') END = ?2
             ORDER BY (job_type = 'quick_scan') LIMIT 1",
            params![library_id, job_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
        .ok_or_else(|| anyhow::anyhow!("INVALID_PARAMS"))?;
    let cursor: ScanCheckpointCursor =
        serde_json::from_str(&cursor_json).map_err(|_| anyhow::anyhow!("INVALID_PARAMS"))?;
    let changed = tx.execute(
        "UPDATE background_jobs SET status = ?1, failed_items = 0, error_message = NULL,
            current_item_label = '等待从断点继续扫描', updated_at = ?2
         WHERE job_id = ?3 AND library_id = ?4 AND job_type = 'quick_scan'
           AND status IN ('paused', 'failed', 'queued', 'running')
           AND EXISTS (SELECT 1 FROM watch_roots r WHERE r.library_id = ?4 AND r.root_id = ?5 AND r.abs_path = ?6)",
        params![status, now, job_id, library_id, cursor.root_id, cursor.abs_path],
    )?;
    anyhow::ensure!(changed == 1, "INVALID_PARAMS");
    tx.execute(
        "UPDATE job_checkpoints SET phase = 'scanning', updated_at = ?1
         WHERE library_id = ?2 AND job_type = ?3",
        params![now, library_id, checkpoint_key],
    )?;
    Ok(())
}

pub(crate) fn fail_resumed_scan(
    conn: &mut Connection,
    library_id: &str,
    cursor: &ScanCheckpointCursor,
    identity: &str,
) -> Result<()> {
    let tx = conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    if scan_can_resume(&tx, library_id, cursor, identity)? {
        let now = Database::now();
        tx.execute(
            "UPDATE job_checkpoints SET phase = 'failed', updated_at = ?1
             WHERE library_id = ?2 AND job_type IN ('quick_scan', 'quick_scan:' || ?3)
               AND CASE WHEN json_valid(cursor_json) THEN json_extract(cursor_json, '$.scan_job_id') END = ?3",
            params![now, library_id, cursor.scan_job_id],
        )?;
        tx.execute(
            "UPDATE background_jobs SET status = 'failed', updated_at = ?1,
                error_message = '恢复扫描失败，请重试' WHERE job_id = ?2",
            params![now, cursor.scan_job_id],
        )?;
    }
    tx.commit()?;
    Ok(())
}

fn jobs_signature(jobs: &[Value]) -> String {
    let mut sig = String::with_capacity(jobs.len() * 48);
    for j in jobs {
        sig.push_str(j["job_type"].as_str().unwrap_or(""));
        sig.push('|');
        sig.push_str(j["status"].as_str().unwrap_or(""));
        sig.push('|');
        sig.push_str(&j["processed_items"].as_i64().unwrap_or(0).to_string());
        sig.push('|');
        sig.push_str(&j["failed_items"].as_i64().unwrap_or(0).to_string());
        sig.push('|');
        sig.push_str(&j["total_items"].as_i64().unwrap_or(0).to_string());
        sig.push('|');
        sig.push_str(j["updated_at"].as_str().unwrap_or(""));
        sig.push(';');
    }
    sig
}

fn query_db_truth_snapshot(conn: &Connection, library_id: &str) -> DbTruthSnapshot {
    let (online_total, hash_done, thumb_done): (i64, i64, i64) = conn
        .query_row(
            "SELECT
                COUNT(DISTINCT a.asset_id),
                COUNT(DISTINCT CASE WHEN f.hash_state = 'verified' THEN a.asset_id END),
                COUNT(DISTINCT CASE WHEN a.thumb_rel_path IS NOT NULL THEN a.asset_id END)
             FROM logical_assets a
             JOIN file_instances f ON f.asset_id = a.asset_id
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
               AND a.vault_state = 'none' AND a.is_deleted = 0",
            [library_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap_or((0, 0, 0));

    if online_total == 0 {
        let has_online_roots: i64 = conn
            .query_row(
                "SELECT COUNT(*) FROM watch_roots WHERE library_id = ?1 AND is_online = 1",
                [library_id],
                |r| r.get(0),
            )
            .unwrap_or(0);
        return DbTruthSnapshot {
            online_total: 0,
            has_online_roots,
            sem_done: 0,
            sem_failed: 0,
            hash_done: 0,
            thumb_done: 0,
            core_done: 0,
            core_failed: 0,
        };
    }

    let active_scope = "SELECT DISTINCT a.asset_id
         FROM logical_assets a
         JOIN file_instances f ON f.asset_id = a.asset_id
         JOIN watch_roots r ON r.root_id = f.watch_root_id
         WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
           AND a.vault_state = 'none' AND a.is_deleted = 0";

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

    let (sem_failed, core_done, core_failed): (i64, i64, i64) = conn
        .query_row(
            &format!(
                "SELECT
                    COUNT(DISTINCT CASE WHEN c.capability IN ('siglip2', 'video_siglip2', 'video_timeline') AND c.status = 'failed' THEN c.asset_id END),
                    COUNT(DISTINCT CASE WHEN c.capability IN ('core_vision', 'video_timeline') AND c.status = 'done' THEN c.asset_id END),
                    COUNT(DISTINCT CASE WHEN c.capability IN ('core_vision', 'video_timeline') AND c.status = 'failed' THEN c.asset_id END)
                 FROM analysis_capability_state c
                 WHERE c.asset_id IN ({active_scope})"
            ),
            [library_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap_or((0, 0, 0));

    DbTruthSnapshot {
        online_total,
        has_online_roots: 1,
        sem_done,
        sem_failed,
        hash_done,
        thumb_done,
        core_done,
        core_failed,
    }
}

/// 用数据库真实资产与向量状态校准 `background_jobs` 展示值，彻底杜绝“未识别却显示已完成”的假绿勾。
pub(crate) fn reconcile_jobs_with_db_truth(
    conn: &Connection,
    library_id: &str,
    global_policy: &str,
    jobs: &mut [Value],
) {
    let cache_key = conn
        .path()
        .filter(|p| !p.is_empty() && *p != ":memory:")
        .map(|p| (p.to_string(), library_id.to_string()));
    let sig = cache_key.as_ref().map(|_| jobs_signature(jobs));
    let cached = cache_key.as_ref().and_then(|key| {
        let s = sig.as_deref()?;
        let guard = TRUTH_CACHE.get_or_init(|| Mutex::new(HashMap::new())).lock().ok()?;
        let entry = guard.get(key)?;
        if entry.cached_at.elapsed() <= TRUTH_CACHE_TTL && entry.signature == s {
            Some(entry.snapshot)
        } else {
            None
        }
    });

    let snap = match cached {
        Some(s) => s,
        None => {
            let fresh = query_db_truth_snapshot(conn, library_id);
            if let (Some(key), Some(signature)) = (cache_key, sig) {
                if let Ok(mut guard) = TRUTH_CACHE.get_or_init(|| Mutex::new(HashMap::new())).lock() {
                    if guard.len() >= 32 {
                        guard.retain(|_, v| v.cached_at.elapsed() <= TRUTH_CACHE_TTL);
                    }
                    guard.insert(
                        key,
                        CachedTruth {
                            signature,
                            cached_at: Instant::now(),
                            snapshot: fresh,
                        },
                    );
                }
            }
            fresh
        }
    };

    if snap.online_total == 0 {
        if snap.has_online_roots == 0 {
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

    let DbTruthSnapshot {
        online_total,
        sem_done,
        sem_failed,
        hash_done,
        thumb_done,
        core_done,
        core_failed,
        ..
    } = snap;

    #[cfg(target_os = "macos")]
    let (sem_installed, sem_enabled) = (
        crate::siglip2::vision_installed(),
        crate::model_lifecycle::runtime_performance_config().enable_siglip2,
    );
    #[cfg(not(target_os = "macos"))]
    let (sem_installed, sem_enabled) = (false, false);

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
            // 模型权重缺失或开关关闭时，绝不允许假报 running / queued
            if kind == "semantic_embed" && (!sem_installed || !sem_enabled) && done + failed < online_total {
                obj.insert("status".into(), json!("paused"));
                let msg = if !cfg!(target_os = "macos") {
                    "当前平台不支持 SigLIP2 模型推理"
                } else if !sem_installed {
                    "未检测到 SigLIP2 模型文件，请在设置中下载"
                } else {
                    "已关闭 SigLIP2 模型推理开关"
                };
                obj.insert("current_item_label".into(), json!(msg));
            }
        }
    }
}
