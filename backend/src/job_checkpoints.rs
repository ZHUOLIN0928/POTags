mod truth;
#[allow(unused_imports)]
pub(crate) use truth::{cached_capability_counts, reconcile_jobs_with_db_truth};

use crate::db::Database;
use crate::engine::Engine;
use anyhow::Result;
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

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

/// 在移除监听目录或清空索引后收敛库内全部后台任务，防止无目录/无资产时残留 running 僵尸任务。
pub(crate) fn reconcile_jobs_after_root_detach(
    tx: &rusqlite::Transaction<'_>,
    library_id: &str,
    now: &str,
    idle_label: &str,
) -> Result<usize> {
    let remaining_roots: i64 = tx.query_row(
        "SELECT COUNT(*) FROM watch_roots WHERE library_id = ?1",
        [library_id],
        |r| r.get(0),
    )?;
    let remaining_active_assets: i64 = tx.query_row(
        "SELECT COUNT(DISTINCT a.asset_id) FROM logical_assets a
         JOIN file_instances f ON f.asset_id = a.asset_id
         JOIN watch_roots r ON r.root_id = f.watch_root_id
         WHERE r.library_id = ?1 AND a.is_deleted = 0 AND a.vault_state = 'none'",
        [library_id],
        |r| r.get(0),
    )?;
    if remaining_roots == 0 {
        tx.execute(
            "DELETE FROM job_checkpoints WHERE library_id = ?1
               AND (job_type = 'quick_scan' OR job_type GLOB 'quick_scan:*')",
            [library_id],
        )?;
        let updated = tx.execute(
            "UPDATE background_jobs
             SET status = 'completed', total_items = 0, processed_items = 0, failed_items = 0,
                 error_message = NULL, current_item_label = ?1, updated_at = ?2
             WHERE library_id = ?3
               AND (status IN ('queued', 'running', 'paused', 'failed') OR total_items > 0)",
            params![idle_label, now, library_id],
        )?;
        return Ok(updated);
    }
    if remaining_active_assets == 0 {
        // 仍有其他监听目录（可能尚在暂停/待首扫），绝不能误删兄弟目录的 quick_scan 断点
        let updated = tx.execute(
            "UPDATE background_jobs
             SET status = 'completed', total_items = 0, processed_items = 0, failed_items = 0,
                 error_message = NULL, current_item_label = ?1, updated_at = ?2
             WHERE library_id = ?3
               AND job_type IN ('blake3_hash', 'thumbnail_gen', 'ocr_extract', 'ai_provenance', 'semantic_embed')
               AND (status IN ('queued', 'running', 'paused', 'failed') OR total_items > 0)",
            params![idle_label, now, library_id],
        )?;
        return Ok(updated);
    }
    let updated = tx.execute(
        "UPDATE background_jobs
         SET total_items = ?1,
             processed_items = MIN(processed_items, ?1),
             updated_at = ?2
         WHERE library_id = ?3
           AND job_type IN ('blake3_hash', 'thumbnail_gen', 'ocr_extract', 'ai_provenance', 'semantic_embed')
           AND total_items > ?1",
        params![remaining_active_assets, now, library_id],
    )?;
    Ok(updated)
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
