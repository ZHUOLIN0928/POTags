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
        "SELECT library_id, job_type, phase, cursor_json, processed_items, total_items, updated_at
         FROM job_checkpoints WHERE library_id = ?1 AND job_type = ?2",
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
        "DELETE FROM job_checkpoints WHERE library_id = ?1 AND job_type = ?2",
        params![library_id, job_type],
    )?;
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
    let pending: Vec<(String, ScanCheckpointCursor)> = {
        let Ok(db) = engine.db.lock() else { return 0 };
        let Ok(mut stmt) = db.conn.prepare(
            "SELECT c.library_id, c.cursor_json
             FROM job_checkpoints c
             JOIN libraries l ON l.library_id = c.library_id
             WHERE c.job_type = 'quick_scan' AND c.phase = 'scanning' AND l.merge_state = 'active'",
        ) else {
            return 0;
        };
        let Ok(rows) = stmt.query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))) else {
            return 0;
        };
        rows.flatten()
            .filter_map(|(lib_id, raw)| {
                serde_json::from_str::<ScanCheckpointCursor>(&raw)
                    .ok()
                    .map(|cur| (lib_id, cur))
            })
            .collect()
    };

    let mut resumed = 0usize;
    for (lib_id, cursor) in pending {
        if engine.resume_scan_from_checkpoint(&lib_id, cursor).unwrap_or(false) {
            resumed += 1;
        }
    }
    resumed
}

/// 用数据库真实资产与向量状态校准 `background_jobs` 展示值，彻底杜绝“未识别却显示已完成”的假绿勾。
pub(crate) fn reconcile_jobs_with_db_truth(
    conn: &Connection,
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
                let msg = if !sem_installed {
                    "未检测到 SigLIP2 模型文件，请在设置中下载"
                } else {
                    "已关闭 SigLIP2 模型推理开关"
                };
                obj.insert("current_item_label".into(), json!(msg));
            }
        }
    }
}
