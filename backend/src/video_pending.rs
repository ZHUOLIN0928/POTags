//! 视频的分析与进度按逻辑资产计数，不按备份盘上的文件实例计数。
use anyhow::{anyhow, Result};
use rusqlite::{params, Connection, OptionalExtension, Transaction};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

pub const CAP_VIDEO_TIMELINE: (&str, &str) = ("video_timeline", "v1");
pub const CAP_VIDEO_SIGLIP2: (&str, &str) = ("video_siglip2", crate::siglip2::SIGLIP2_MODEL_NAME);
pub const VIDEO_TIMELINE_JOB_PREFIX: &str = "job-video-timeline:";
const PRIORITY_QUEUE_PREFIX: &str = "priority_queue:";
const MAX_PRIORITY_QUEUE_LEN: usize = 5_000;

pub(crate) fn video_timeline_job_id(library_id: &str) -> String {
    format!("{VIDEO_TIMELINE_JOB_PREFIX}{library_id}")
}

fn video_timeline_pause_key(library_id: &str) -> String {
    format!("job_paused:{library_id}:video_timeline")
}

fn priority_queue_key(library_id: &str) -> String {
    format!("{PRIORITY_QUEUE_PREFIX}{library_id}")
}

pub(crate) fn is_video_timeline_paused(conn: &Connection, library_id: &str) -> bool {
    conn.query_row(
        "SELECT value FROM schema_meta WHERE key = ?1",
        [video_timeline_pause_key(library_id)],
        |r| r.get::<_, String>(0),
    )
    .optional()
    .ok()
    .flatten()
    .as_deref()
        == Some("1")
}

pub(crate) fn set_video_timeline_paused(conn: &Connection, library_id: &str, paused: bool) -> Result<()> {
    let key = video_timeline_pause_key(library_id);
    if paused {
        conn.execute("INSERT OR REPLACE INTO schema_meta(key, value) VALUES(?1, '1')", [key])?;
    } else {
        conn.execute("DELETE FROM schema_meta WHERE key = ?1", [key])?;
    }
    Ok(())
}

/// 依据在线视频真实能力状态合成独立的 `video_timeline` 进度行（规避 `background_jobs` 旧 CHECK 约束）。
pub(crate) fn synthesize_video_timeline_job(
    conn: &Connection,
    library_id: &str,
    global_policy: &str,
) -> Option<Value> {
    let (total, done, failed, pending_hash, updated_at): (i64, i64, i64, i64, Option<String>) = conn
        .query_row(
            "SELECT COUNT(DISTINCT a.asset_id),
                    COUNT(DISTINCT CASE WHEN c.status = 'done' THEN a.asset_id END),
                    COUNT(DISTINCT CASE WHEN c.status = 'failed' THEN a.asset_id END),
                    COUNT(DISTINCT CASE WHEN f.hash_state = 'pending' AND COALESCE(c.status, '') NOT IN ('done', 'failed') THEN a.asset_id END),
                    MAX(c.updated_at)
             FROM logical_assets a
             JOIN file_instances f ON f.asset_id = a.asset_id
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             LEFT JOIN analysis_capability_state c
               ON c.asset_id = a.asset_id AND c.capability = ?2 AND c.model_version = ?3
             WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
               AND a.media_kind = 'video' AND a.vault_state = 'none' AND a.is_deleted = 0",
            params![library_id, CAP_VIDEO_TIMELINE.0, CAP_VIDEO_TIMELINE.1],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
        )
        .ok()?;
    if total <= 0 {
        return None;
    }
    let done = done.min(total);
    let failed = failed.min(total.saturating_sub(done));
    let pending = total.saturating_sub(done + failed);
    let row_paused = is_video_timeline_paused(conn, library_id);
    let status = if pending == 0 {
        if failed > 0 && done == 0 { "failed" } else { "completed" }
    } else if global_policy == "paused" || row_paused {
        "paused"
    } else if done + failed > 0 {
        "running"
    } else {
        "queued"
    };
    let schedule_policy = match global_policy {
        "immediate" => "immediate",
        "auto" => "auto",
        _ => "idle_only",
    };
    let label = match status {
        "paused" if global_policy == "paused" => format!("后台已暂停 · 待解析 {pending} 段视频"),
        "paused" => format!("已暂停 · 待解析 {pending} 段视频"),
        "completed" if failed == 0 => format!("已完成 {done} 段视频时间轴与语义解析"),
        "completed" => format!("已完成 {done}/{total} 段（{failed} 段失败，可点击重试）"),
        "failed" => format!("视频时间轴解析失败（{failed}/{total} 段，可点击重试）"),
        "running" if failed > 0 => format!("正在解析视频时间轴 ({}/{total} · {failed} 失败)", done + failed),
        "running" => format!("正在解析视频时间轴 ({}/{total})", done + failed),
        _ if pending_hash > 0 && pending_hash >= pending => format!("等待 BLAKE3 校验后解析视频 ({total} 段)"),
        _ => format!("待解析 {pending} 段视频关键帧与时间轴"),
    };
    Some(json!({
        "job_id": video_timeline_job_id(library_id),
        "job_type": "video_timeline",
        "title": "视频时间轴与语义解析",
        "status": status,
        "schedule_policy": schedule_policy,
        "total_items": total,
        "processed_items": done,
        "failed_items": failed,
        "current_item_label": label,
        "updated_at": updated_at.unwrap_or_else(crate::db::Database::now),
    }))
}

pub(crate) fn toggle_video_timeline_pause(tx: &Transaction<'_>, job_id: &str) -> Result<Option<&'static str>> {
    let Some(library_id) = job_id.strip_prefix(VIDEO_TIMELINE_JOB_PREFIX) else {
        return Ok(None);
    };
    let exists = tx
        .query_row("SELECT 1 FROM libraries WHERE library_id = ?1", [library_id], |_| Ok(()))
        .optional()?
        .is_some();
    if !exists {
        return Err(anyhow!("ASSET_NOT_FOUND"));
    }
    let global_policy: String = tx
        .query_row("SELECT policy FROM analysis_library_policy WHERE library_id = ?1", [library_id], |r| r.get(0))
        .optional()?
        .unwrap_or_else(|| "idle_only".into());
    let current = synthesize_video_timeline_job(tx, library_id, &global_policy);
    if matches!(current.as_ref().and_then(|j| j["status"].as_str()), Some("completed")) {
        return Ok(Some("completed"));
    }
    let was_paused = is_video_timeline_paused(tx, library_id);
    if was_paused || global_policy == "paused" {
        set_video_timeline_paused(tx, library_id, false)?;
        Ok(Some("queued"))
    } else {
        set_video_timeline_paused(tx, library_id, true)?;
        Ok(Some("paused"))
    }
}

pub(crate) fn requeue_video_timeline_in_tx(
    tx: &Transaction<'_>,
    library_id: &str,
    target_job_id: Option<&str>,
    force_all: bool,
    status: &str,
    now: &str,
) -> Result<Value> {
    if status != "paused" {
        set_video_timeline_paused(tx, library_id, false)?;
    }
    let video_scope = "SELECT DISTINCT a.asset_id
         FROM logical_assets a
         JOIN file_instances f ON f.asset_id = a.asset_id
         JOIN watch_roots r ON r.root_id = f.watch_root_id
         WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
           AND a.media_kind = 'video' AND a.vault_state = 'none' AND a.is_deleted = 0";
    let video_total: i64 = tx.query_row(&format!("SELECT COUNT(*) FROM ({video_scope})"), [library_id], |r| r.get(0))?;
    let status_cond = if force_all { "" } else { " AND status != 'done'" };
    let cleared = tx.execute(
        &format!(
            "DELETE FROM analysis_capability_state
             WHERE asset_id IN ({video_scope}) AND capability IN (?2, ?3){status_cond}"
        ),
        params![library_id, CAP_VIDEO_TIMELINE.0, CAP_VIDEO_SIGLIP2.0],
    )?;
    if status != "paused" {
        let _ = tx.execute(
            "UPDATE background_jobs SET status = 'queued', failed_items = 0, updated_at = ?1
             WHERE library_id = ?2 AND job_type IN ('ocr_extract', 'ai_provenance') AND status = 'completed'",
            params![now, library_id],
        );
    }
    let fallback_id = video_timeline_job_id(library_id);
    Ok(json!({
        "job_id": target_job_id.unwrap_or(&fallback_id),
        "job_type": "video_timeline",
        "force_all": force_all,
        "online_total": video_total,
        "cleared_capabilities": cleared,
        "status": status,
    }))
}

type PriorityCache = HashMap<(String, String), (u64, Vec<String>, String)>;
static PRIORITY_CACHE: OnceLock<Mutex<PriorityCache>> = OnceLock::new();

fn resolve_aliases_batch<'a>(conn: &Connection, ids: impl Iterator<Item = &'a str>) -> HashMap<String, String> {
    let query_ids: Vec<&str> = ids.collect();
    let Ok(json_arr) = (!query_ids.is_empty()).then(|| serde_json::to_string(&query_ids)).transpose() else { return HashMap::new(); };
    let Some(json_arr) = json_arr else { return HashMap::new(); };
    let Ok(mut stmt) = conn.prepare_cached("SELECT old_asset_id, canonical_asset_id FROM asset_id_aliases WHERE old_asset_id IN (SELECT value FROM json_each(?1))") else { return HashMap::new(); };
    stmt.query_map([json_arr], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))).ok()
        .map(|rows| rows.filter_map(std::result::Result::ok).collect()).unwrap_or_default()
}

fn load_priority_cached(conn: &Connection, library_id: &str) -> (Vec<String>, Option<String>) {
    let raw: Option<String> = conn
        .query_row("SELECT value FROM schema_meta WHERE key = ?1", [priority_queue_key(library_id)], |r| r.get(0))
        .optional().ok().flatten();
    let Some(raw) = raw else { return (Vec::new(), None) };
    let no_temp = !raw.contains("temp:");
    let cache_key = (conn.path().unwrap_or("").to_string(), library_id.to_string());
    let h = raw.bytes().fold(0xcbf2_9ce4_8422_2325u64, |acc, b| (acc ^ u64::from(b)).wrapping_mul(0x1000_0000_01b3));
    if no_temp {
        let guard = PRIORITY_CACHE.get_or_init(|| Mutex::new(HashMap::new())).lock().unwrap_or_else(|e| e.into_inner());
        if let Some((_, ids, j)) = guard.get(&cache_key).filter(|(ch, _, _)| *ch == h) {
            return (ids.clone(), (!j.is_empty()).then(|| j.clone()));
        }
    }
    let parsed: Vec<String> = serde_json::from_str(&raw).unwrap_or_default();
    let aliases = if no_temp { HashMap::new() } else { resolve_aliases_batch(conn, parsed.iter().filter(|id| id.starts_with("temp:")).map(String::as_str)) };
    let (mut seen, mut resolved) = (HashSet::with_capacity(parsed.len()), Vec::with_capacity(parsed.len()));
    for id in parsed {
        let canonical = aliases.get(&id).cloned().unwrap_or(id);
        if seen.insert(canonical.clone()) { resolved.push(canonical); }
    }
    let json_str = if resolved.is_empty() { String::new() } else { serde_json::to_string(&resolved).unwrap_or_default() };
    if no_temp {
        let mut guard = PRIORITY_CACHE.get_or_init(|| Mutex::new(HashMap::new())).lock().unwrap_or_else(|e| e.into_inner());
        if guard.len() >= 64 { guard.clear(); }
        guard.insert(cache_key, (h, resolved.clone(), json_str.clone()));
    }
    (resolved, (!json_str.is_empty()).then_some(json_str))
}

pub(crate) fn load_priority_ids(conn: &Connection, library_id: &str) -> Vec<String> { load_priority_cached(conn, library_id).0 }
pub(crate) fn priority_queue_json(conn: &Connection, library_id: &str) -> Option<String> { load_priority_cached(conn, library_id).1 }

fn save_priority_ids(conn: &Connection, library_id: &str, ids: &[String]) -> Result<()> {
    let key = priority_queue_key(library_id);
    if ids.is_empty() { conn.execute("DELETE FROM schema_meta WHERE key = ?1", [key])?; }
    else { conn.execute("INSERT OR REPLACE INTO schema_meta(key, value) VALUES(?1, ?2)", params![key, serde_json::to_string(ids)?])?; }
    Ok(())
}

pub(crate) fn pending_paths_with_priority(conn: &Connection, base_sql: &str, asset_col: &str, order_clause: &str, library_id: &str, max: usize) -> Result<Vec<(String, PathBuf)>> {
    if let Some(pq) = priority_queue_json(conn, library_id) {
        let sql = format!("{base_sql} ORDER BY COALESCE((SELECT CAST(p.key AS INTEGER) FROM json_each(?3) p WHERE p.value = {asset_col} LIMIT 1), 2147483647) ASC, {order_clause} LIMIT ?2");
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(params![library_id, max as i64, pq], |r| Ok((r.get::<_, String>(0)?, PathBuf::from(r.get::<_, String>(1)?).join(r.get::<_, String>(2)?))))?;
        return Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?);
    }
    crate::scheduler::pending_asset_paths(conn, &format!("{base_sql} ORDER BY {order_clause} LIMIT ?2"), library_id, max)
}

fn pending_id_set(conn: &Connection, library_id: &str, ids: &[&str]) -> Result<HashSet<String>> {
    if ids.is_empty() { return Ok(HashSet::new()); }
    #[cfg(target_os = "macos")]
    let sem_enabled = i64::from(crate::siglip2::vision_available());
    #[cfg(not(target_os = "macos"))]
    let sem_enabled = 0i64;
    let mut stmt = conn.prepare_cached(
        "SELECT DISTINCT j.value FROM json_each(?1) j
         JOIN logical_assets a ON a.asset_id = j.value
         JOIN file_instances f ON f.asset_id = a.asset_id
         JOIN watch_roots r ON r.root_id = f.watch_root_id
         WHERE r.library_id = ?2 AND r.is_online = 1 AND f.role = 'primary' AND a.vault_state = 'none' AND a.is_deleted = 0
           AND (f.hash_state = 'pending' OR a.thumb_rel_path IS NULL
               OR (a.media_kind != 'video' AND NOT EXISTS (SELECT 1 FROM analysis_capability_state c WHERE c.asset_id = a.asset_id AND c.capability = 'core_vision' AND c.model_version = 'v2' AND c.status IN ('done', 'failed')))
               OR (a.media_kind != 'video' AND ?3 = 1 AND NOT EXISTS (SELECT 1 FROM analysis_capability_state c WHERE c.asset_id = a.asset_id AND c.capability = 'siglip2' AND c.model_version = ?4 AND c.status IN ('done', 'failed')))
               OR (a.media_kind = 'video' AND NOT EXISTS (SELECT 1 FROM analysis_capability_state c WHERE c.asset_id = a.asset_id AND c.capability = ?5 AND c.model_version = ?6 AND c.status IN ('done', 'failed')))
               OR (a.media_kind = 'video' AND ?3 = 1 AND NOT EXISTS (SELECT 1 FROM analysis_capability_state c WHERE c.asset_id = a.asset_id AND c.capability = ?7 AND c.model_version = ?8 AND c.status IN ('done', 'failed'))))",
    )?;
    let rows = stmt.query_map(
        params![serde_json::to_string(ids)?, library_id, sem_enabled, crate::siglip2::SIGLIP2_MODEL_NAME, CAP_VIDEO_TIMELINE.0, CAP_VIDEO_TIMELINE.1, CAP_VIDEO_SIGLIP2.0, CAP_VIDEO_SIGLIP2.1],
        |r| r.get::<_, String>(0),
    )?;
    Ok(rows.collect::<rusqlite::Result<HashSet<_>>>()?)
}

/// 惰性清理优先队列中已删除、进保险箱或已无待处理任务的资产 ID。
#[allow(dead_code)]
pub(crate) fn prune_priority_queue_in_tx(tx: &Transaction<'_>, library_id: &str) -> Result<usize> {
    let mut ids = load_priority_ids(tx, library_id);
    let before = ids.len();
    if before == 0 { return Ok(0); }
    let refs: Vec<&str> = ids.iter().map(String::as_str).collect();
    let keep = pending_id_set(tx, library_id, &refs)?;
    ids.retain(|id| keep.contains(id));
    let removed = before - ids.len();
    if removed > 0 { save_priority_ids(tx, library_id, &ids)?; }
    Ok(removed)
}

/// 将指定相簿或资产列表中仍待分析的资产提权到后台队列最前（写入 `schema_meta`，跨重启与并发均确定）。
pub(crate) fn jobs_prioritize_in_tx(tx: &Transaction<'_>, p: &Value) -> Result<Value> {
    let mut lib_id = p.get("library_id").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
    let album_id = p.get("album_id").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
    let mut raw_ids: Vec<String> = match p.get("asset_ids") {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::Array(items)) => items.iter().filter_map(Value::as_str).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string).collect(),
        Some(_) => return Err(anyhow!("INVALID_PARAMS")),
    };
    if album_id.is_none() && raw_ids.is_empty() { return Err(anyhow!("INVALID_PARAMS")); }
    if let Some(ref lid) = lib_id {
        if tx.query_row("SELECT 1 FROM libraries WHERE library_id = ?1", [lid], |_| Ok(())).optional()?.is_none() {
            return Err(anyhow!("LIBRARY_NOT_FOUND"));
        }
    }
    if let Some(aid) = album_id {
        let origin_lib: String = tx.query_row("SELECT origin_library_id FROM albums WHERE album_id = ?1", [aid], |r| r.get(0))
            .optional()?.ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?;
        if lib_id.is_none() { lib_id = Some(origin_lib); }
        let mut stmt = tx.prepare("SELECT asset_id FROM album_assets WHERE album_id = ?1 ORDER BY sort_order ASC, added_at ASC")?;
        for row in stmt.query_map([aid], |r| r.get::<_, String>(0))? { raw_ids.push(row?); }
    }
    let aliases = resolve_aliases_batch(tx, raw_ids.iter().map(String::as_str));
    let requested: Vec<String> = raw_ids.into_iter().map(|id| aliases.get(&id).cloned().unwrap_or(id)).collect();
    if lib_id.is_none() {
        for id in &requested {
            if let Some(origin) = tx.query_row("SELECT origin_library_id FROM logical_assets WHERE asset_id = ?1", [id], |r| r.get::<_, String>(0)).optional()? {
                lib_id = Some(origin);
                break;
            }
        }
    }
    let Some(library_id) = lib_id else {
        return Ok(json!({ "prioritized_count": 0, "pending_count": 0, "queue_size": 0, "asset_ids": [] }));
    };
    let existing = load_priority_ids(tx, &library_id);
    let all_refs: Vec<&str> = requested.iter().chain(&existing).map(String::as_str).collect();
    let keep = pending_id_set(tx, &library_id, &all_refs)?;
    let mut seen = HashSet::new();
    let mut new_pending: Vec<String> = requested.into_iter().filter(|id| keep.contains(id) && seen.insert(id.clone())).collect();
    let mut merged = new_pending.clone();
    for id in existing {
        if merged.len() >= MAX_PRIORITY_QUEUE_LEN { break; }
        if keep.contains(&id) && seen.insert(id.clone()) { merged.push(id); }
    }
    merged.truncate(MAX_PRIORITY_QUEUE_LEN);
    new_pending.truncate(MAX_PRIORITY_QUEUE_LEN);
    save_priority_ids(tx, &library_id, &merged)?;
    Ok(json!({ "library_id": library_id, "prioritized_count": new_pending.len(), "pending_count": new_pending.len(), "queue_size": merged.len(), "asset_ids": new_pending }))
}

// 每个资产最多试四份，避免损坏的多副本视频无界占用解码器。
const MAX_COPIES: usize = 4;

pub(crate) struct PendingVideo {
    pub(crate) asset_id: String,
    paths: Vec<PathBuf>,
}

impl PendingVideo {
    // 不持有读连接。首个成功结果即为该资产在本批唯一的写回结果。
    pub(crate) fn try_copies<T>(
        self,
        mut extract: impl FnMut(&Path) -> Result<T>,
    ) -> (String, Option<T>) {
        let result = self.paths.iter().find_map(|path| match extract(path) {
            Ok(val) => Some(val),
            Err(err) => {
                eprintln!("[video_pending] 提取副本失败 ({}): {err:#}", path.display());
                None
            }
        });
        (self.asset_id, result)
    }
}

const ELIGIBLE: &str = "
    FROM file_instances f
    JOIN watch_roots r ON r.root_id = f.watch_root_id
    JOIN logical_assets a ON a.asset_id = f.asset_id
    WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
      AND f.hash_state = 'verified' AND a.media_kind = 'video'
      AND a.vault_state = 'none' AND a.is_deleted = 0";

pub(crate) fn select_batch(
    conn: &Connection,
    library_id: &str,
    max: usize,
    use_semantic: bool,
) -> Result<Vec<PendingVideo>> {
    // 与旧查询一样只拼入固定的能力常量；库 ID 等运行时数据仍使用绑定参数。
    let missing = |(cap, version): (&str, &str)| {
        format!(
            "NOT EXISTS (
                 SELECT 1 FROM analysis_capability_state c
                 WHERE c.asset_id = f.asset_id AND c.capability = '{cap}' AND c.model_version = '{version}'
                   AND c.status IN ('done', 'failed')
             )"
        )
    };
    let timeline = missing(CAP_VIDEO_TIMELINE);
    let semantic = if use_semantic {
        format!(" OR {}", missing(CAP_VIDEO_SIGLIP2))
    } else {
        String::new()
    };
    let priority_json = priority_queue_json(conn, library_id);
    // 只在小窗口内去重，不对整个媒体库 GROUP BY。重复副本异常多时允许本批少取。
    let order = if priority_json.is_some() {
        "COALESCE((SELECT CAST(p.key AS INTEGER) FROM json_each(?3) p WHERE p.value = f.asset_id LIMIT 1), 2147483647) ASC, f.created_at"
    } else {
        "f.created_at"
    };
    let sql = format!("SELECT f.asset_id {ELIGIBLE} AND ({timeline}{semantic}) ORDER BY {order} LIMIT ?2");
    let mut candidates = conn.prepare(&sql)?;
    let limit = max.saturating_mul(MAX_COPIES).min(i64::MAX as usize) as i64;
    let ids: Vec<String> = if let Some(ref pj) = priority_json {
        candidates.query_map(params![library_id, limit, pj], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?
    } else {
        candidates.query_map(params![library_id, limit], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?
    };
    // 副本可能来自稍后加入的另一块盘，不一定在候选窗口内。按 asset_id 索引查找。
    let mut copies = conn.prepare(&format!(
        "SELECT r.abs_path, f.rel_path, f.blake3_hash {ELIGIBLE}
           AND f.asset_id = ?2
         ORDER BY CASE WHEN f.asset_id = 'b3:' || f.blake3_hash THEN 0 ELSE 1 END,
                  f.created_at, f.file_id LIMIT ?3"
    ))?;
    let mut batch = Vec::<PendingVideo>::new();
    for asset_id in ids {
        if batch.iter().any(|v| v.asset_id == asset_id) {
            continue;
        }
        let mut paths = Vec::new();
        let mut digest = None;
        for row in copies.query_map(params![library_id, asset_id, MAX_COPIES], |r| {
            let path = PathBuf::from(r.get::<_, String>(0)?).join(r.get::<_, String>(1)?);
            Ok((path, r.get::<_, Option<String>>(2)?))
        })? {
            // 原路径上的文件可能已被替换。旧库仍可处理首选文件，但只有完整
            // BLAKE3 相同的副本才能替代它，不能仅凭相同的逻辑 ID 切换内容。
            let (path, hash) = row?;
            if paths.is_empty() {
                digest = hash.filter(|h| !h.is_empty());
            } else if digest.is_none() || digest != hash {
                continue;
            }
            if !paths.contains(&path) {
                paths.push(path);
            }
        }
        if !paths.is_empty() {
            batch.push(PendingVideo { asset_id, paths });
            if batch.len() == max {
                break;
            }
        }
    }
    Ok(batch)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Database;

    fn database() -> Result<Connection> {
        let conn = Database::open(":memory:")?.conn;
        conn.execute_batch(
            "INSERT INTO libraries(library_id,name,created_at,updated_at)
             VALUES ('l','main','t','t'),('x','other','t','t');
             INSERT INTO watch_roots(root_id,library_id,display_name,abs_path,is_online,created_at)
             VALUES ('a','l','disk1','/one',1,'t'),('b','l','disk2','/two',1,'t'),
                    ('c','l','offline','/offline',0,'t'),('d','x','foreign','/other',1,'t');",
        )?;
        Ok(conn)
    }

    fn copy(conn: &Connection, id: &str, root: &str, file: &str) -> Result<()> {
        conn.execute(
            "INSERT OR IGNORE INTO logical_assets
                (asset_id,origin_library_id,media_kind,primary_filename,imported_at,updated_at)
             VALUES (?1,'l','video',?2,'t','t')",
            params![id, file],
        )?;
        conn.execute(
            "INSERT INTO file_instances
                (file_id,asset_id,watch_root_id,rel_path,role,mime_type,byte_size,mtime_ns,
                 quick_hash,hash_state,created_at,blake3_hash)
             VALUES (?1,?2,?3,?1,'primary','video/mp4',1,1,'q','verified',?1,?2)",
            params![file, id, root],
        )?;
        Ok(())
    }

    #[test]
    fn four_backups_decode_once_and_others_can_share_the_batch() -> Result<()> {
        let conn = database()?;
        for id in ["A", "B", "C", "D"] {
            for n in 1..=4 {
                copy(&conn, id, "a", &format!("{id}{n}"))?;
            }
        }
        assert!(select_batch(&conn, "l", 0, false)?.is_empty());
        let mut visits = Vec::new();
        let mut ids = Vec::new();
        for item in select_batch(&conn, "l", 4, false)? {
            let (id, ok) = item.try_copies(|path| {
                visits.push(path.to_path_buf());
                Ok(())
            });
            assert_eq!(ok, Some(()));
            ids.push(id);
        }
        assert_eq!(ids, ["A", "B", "C", "D"]);
        assert_eq!(
            visits,
            ["A1", "B1", "C1", "D1"].map(|file| Path::new("/one").join(file))
        );
        Ok(())
    }

    #[test]
    fn single_slot_falls_back_outside_window_only_to_eligible_copies() -> Result<()> {
        let conn = database()?;
        copy(&conn, "A", "a", "01")?;
        for n in 2..=5 {
            copy(&conn, "B", "a", &format!("0{n}"))?;
        }
        copy(&conn, "A", "c", "06")?;
        copy(&conn, "A", "d", "07")?;
        copy(&conn, "A", "a", "08")?;
        copy(&conn, "A", "a", "09")?;
        copy(&conn, "A", "b", "10")?;
        copy(&conn, "A", "b", "11")?;
        conn.execute_batch(
            "UPDATE file_instances SET hash_state='pending' WHERE file_id='08';
             UPDATE file_instances SET role='live_video' WHERE file_id='09';",
        )?;
        let mut visits = Vec::new();
        let (id, result) = select_batch(&conn, "l", 1, false)?
            .pop()
            .unwrap()
            .try_copies(|path| {
                visits.push(path.to_path_buf());
                anyhow::ensure!(path == Path::new("/two/10"), "unreadable");
                Ok(42)
            });
        assert_eq!(id, "A");
        assert_eq!(result, Some(42));
        assert_eq!(visits, [Path::new("/one/01"), Path::new("/two/10")]);
        Ok(())
    }

    #[test]
    fn prefer_canonical_content_and_never_substitute_a_different_digest() -> Result<()> {
        let conn = database()?;
        copy(&conn, "b3:original", "a", "01")?;
        copy(&conn, "b3:original", "b", "02")?;
        copy(&conn, "b3:original", "b", "03")?;
        conn.execute_batch(
            "UPDATE file_instances SET blake3_hash = CASE file_id
                WHEN '01' THEN 'replacement' WHEN '02' THEN 'original' END;",
        )?;
        let mut batch = select_batch(&conn, "l", 1, false)?;
        assert_eq!(batch.pop().unwrap().paths, [Path::new("/two/02")]);
        // Missing/mismatched hashes do not starve legacy single-copy assets.
        conn.execute("UPDATE watch_roots SET is_online=0 WHERE root_id='b'", [])?;
        let mut batch = select_batch(&conn, "l", 1, false)?;
        assert_eq!(batch.pop().unwrap().paths, [Path::new("/one/01")]);
        Ok(())
    }

    #[test]
    fn failure_is_bounded_and_existing_capability_filters_still_apply() -> Result<()> {
        let conn = database()?;
        for n in 1..=8 {
            copy(&conn, "A", "a", &n.to_string())?;
        }
        let mut failures = 0;
        let mut batch = select_batch(&conn, "l", 4, true)?;
        assert_eq!(batch.len(), 1);
        let (_, result) = batch.pop().unwrap().try_copies::<()>(|_| {
            failures += 1;
            anyhow::bail!("decode failed")
        });
        assert_eq!(failures, MAX_COPIES);
        assert!(result.is_none());
        conn.execute(
            "INSERT INTO analysis_capability_state VALUES ('A',?1,?2,'failed','t')",
            CAP_VIDEO_TIMELINE,
        )?;
        assert!(select_batch(&conn, "l", 4, false)?.is_empty());
        assert_eq!(select_batch(&conn, "l", 4, true)?.len(), 1);
        conn.execute(
            "INSERT INTO analysis_capability_state VALUES ('A',?1,?2,'done','t')",
            CAP_VIDEO_SIGLIP2,
        )?;
        assert!(select_batch(&conn, "l", 4, true)?.is_empty());
        conn.execute(
            "UPDATE analysis_capability_state SET model_version='old'",
            [],
        )?;
        assert_eq!(select_batch(&conn, "l", 4, false)?.len(), 1);
        conn.execute("UPDATE logical_assets SET is_deleted=1", [])?;
        assert!(select_batch(&conn, "l", 4, true)?.is_empty());
        conn.execute(
            "UPDATE logical_assets SET is_deleted=0,vault_state='encrypted_vault'",
            [],
        )?;
        assert!(select_batch(&conn, "l", 4, true)?.is_empty());
        Ok(())
    }

    #[test]
    fn prioritized_video_is_selected_first() -> Result<()> {
        let conn = database()?;
        copy(&conn, "A", "a", "01")?;
        copy(&conn, "B", "a", "02")?;
        save_priority_ids(&conn, "l", &["B".into()])?;
        let batch = select_batch(&conn, "l", 1, false)?;
        assert_eq!(batch.len(), 1);
        assert_eq!(batch[0].asset_id, "B");
        Ok(())
    }

    #[test]
    fn load_priority_ids_batch_resolves_temp_aliases_and_prunes_done() -> Result<()> {
        let mut conn = database()?;
        copy(&conn, "b3:canon1", "a", "01")?;
        copy(&conn, "b3:canon2", "a", "02")?;
        conn.execute(
            "INSERT INTO asset_id_aliases(old_asset_id, canonical_asset_id, reason, created_at)
             VALUES('temp:old1', 'b3:canon1', 'blake3_promotion', 't')",
            [],
        )?;
        save_priority_ids(
            &conn,
            "l",
            &["temp:old1".into(), "b3:canon1".into(), "b3:canon2".into()],
        )?;
        let loaded = load_priority_ids(&conn, "l");
        assert_eq!(loaded, vec!["b3:canon1", "b3:canon2"]);

        conn.execute(
            "UPDATE logical_assets SET thumb_rel_path = 't.jpg', is_deleted = CASE WHEN asset_id = 'b3:canon1' THEN 1 ELSE 0 END",
            [],
        )?;
        let tx = conn.transaction()?;
        let removed = prune_priority_queue_in_tx(&tx, "l")?;
        tx.commit()?;
        assert_eq!(removed, 1);
        assert_eq!(load_priority_ids(&conn, "l"), vec!["b3:canon2"]);
        Ok(())
    }
}
