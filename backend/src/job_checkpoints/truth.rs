use rusqlite::{params, Connection};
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
    hash_failed: i64,
    thumb_done: i64,
    thumb_failed: i64,
    core_done: i64,
    core_failed: i64,
}

struct CachedTruth {
    signature: String,
    cached_at: Instant,
    snapshot: DbTruthSnapshot,
    capability_counts: serde_json::Map<String, Value>,
}

static TRUTH_CACHE: OnceLock<Mutex<HashMap<(String, String), CachedTruth>>> = OnceLock::new();
const TRUTH_CACHE_TTL: Duration = Duration::from_millis(3500);

fn jobs_signature(jobs: &[Value]) -> String {
    let mut sig = String::with_capacity(jobs.len() * 32);
    for j in jobs {
        sig.push_str(j["job_type"].as_str().unwrap_or(""));
        sig.push('|');
        let status = match j["status"].as_str().unwrap_or("") {
            "completed" | "failed" | "paused" => j["status"].as_str().unwrap_or(""),
            _ => "active",
        };
        sig.push_str(status);
        sig.push(';');
    }
    sig
}

fn query_db_truth_snapshot(conn: &Connection, library_id: &str) -> DbTruthSnapshot {
    let (online_total, hash_done, hash_failed, thumb_done, thumb_failed): (i64, i64, i64, i64, i64) = conn
        .query_row(
            "SELECT
                COUNT(DISTINCT a.asset_id),
                COUNT(DISTINCT CASE WHEN f.hash_state = 'verified' THEN a.asset_id END),
                COUNT(DISTINCT CASE WHEN f.hash_state = 'missing' THEN a.asset_id END),
                COUNT(DISTINCT CASE WHEN a.thumb_rel_path IS NOT NULL AND a.thumb_rel_path != '' THEN a.asset_id END),
                COUNT(DISTINCT CASE WHEN a.thumb_rel_path = '' THEN a.asset_id END)
             FROM logical_assets a
             JOIN file_instances f ON f.asset_id = a.asset_id
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
               AND a.vault_state = 'none' AND a.is_deleted = 0",
            [library_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .unwrap_or((0, 0, 0, 0, 0));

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
            hash_failed: 0,
            thumb_done: 0,
            thumb_failed: 0,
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
        hash_failed,
        thumb_done,
        thumb_failed,
        core_done,
        core_failed,
    }
}

fn query_capability_counts(conn: &Connection, library_id: &str) -> serde_json::Map<String, Value> {
    let mut counts = serde_json::Map::new();
    let sql = format!(
        "SELECT c.capability,
                COALESCE(SUM(CASE WHEN c.status = 'done' THEN 1 ELSE 0 END), 0),
                COALESCE(SUM(CASE WHEN c.status = 'failed' THEN 1 ELSE 0 END), 0)
         FROM analysis_capability_state c
         WHERE c.asset_id IN (
             SELECT a.asset_id FROM logical_assets a
             JOIN file_instances f ON f.asset_id = a.asset_id
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             WHERE {scope} AND r.is_online = 1 AND f.role = 'primary'
               AND a.vault_state = 'none' AND a.is_deleted = 0
         )
         GROUP BY c.capability",
        scope = crate::query_ops::LIBRARY_SCOPE
    );
    if let Ok(mut stmt) = conn.prepare(&sql) {
        if let Ok(rows) = stmt.query_map([library_id], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?, r.get::<_, i64>(2)?))
        }) {
            for row in rows.flatten() {
                counts.insert(row.0, json!({ "done": row.1, "failed": row.2 }));
            }
        }
    }
    counts
}

#[allow(dead_code)]
pub(crate) fn cached_capability_counts(
    conn: &Connection,
    library_id: &str,
) -> serde_json::Map<String, Value> {
    if let Some(key) = conn
        .path()
        .filter(|p| !p.is_empty() && *p != ":memory:")
        .map(|p| (p.to_string(), library_id.to_string()))
    {
        if let Ok(guard) = TRUTH_CACHE.get_or_init(|| Mutex::new(HashMap::new())).lock() {
            if let Some(entry) = guard.get(&key) {
                if entry.cached_at.elapsed() <= TRUTH_CACHE_TTL {
                    return entry.capability_counts.clone();
                }
            }
        }
    }
    query_capability_counts(conn, library_id)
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
            let cap_counts = query_capability_counts(conn, library_id);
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
                            capability_counts: cap_counts,
                        },
                    );
                }
            }
            fresh
        }
    };

    if snap.online_total == 0 {
        for job in jobs.iter_mut() {
            let kind = job["job_type"].as_str().unwrap_or("");
            let is_tracked = matches!(kind, "semantic_embed" | "ocr_extract" | "ai_provenance" | "blake3_hash" | "thumbnail_gen");
            let should_pause = snap.has_online_roots == 0
                && matches!(job["status"].as_str().unwrap_or(""), "completed" | "running" | "queued");
            if is_tracked {
                if let Some(obj) = job.as_object_mut() {
                    obj.insert("total_items".into(), json!(0));
                    obj.insert("processed_items".into(), json!(0));
                    obj.insert("failed_items".into(), json!(0));
                    if should_pause {
                        obj.insert("status".into(), json!("paused"));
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
        hash_failed,
        thumb_done,
        thumb_failed,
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
            "blake3_hash" => (hash_done, hash_failed),
            "thumbnail_gen" => (thumb_done, thumb_failed),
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
