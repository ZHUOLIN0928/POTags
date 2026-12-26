//! 进程内视频分段语义向量 SQ8 紧致矩阵缓存与多段 Max-Pool 检索（`vDSP` 加速 + 精确重排）。
//! 解决长视频因全片向量算术平均导致短时高光画面（如 5 秒烟花/宠物/文字）被其余画面稀释漏召回的问题。
use crate::siglip2_vectors::{dot_product, Sq8Matrix};
use anyhow::Result;
use rusqlite::Connection;
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex, OnceLock,
    },
    time::{Duration, Instant},
};

static VIDEO_LRU_TICK: AtomicU64 = AtomicU64::new(1);
static VIDEO_SEG_EPOCH: AtomicU64 = AtomicU64::new(1);
const DEFAULT_MIN_SEGMENT_SCORE: f32 = 0.045;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct VideoSegmentHit {
    pub start_ms: u64,
    pub end_ms: u64,
    pub score: f32,
}

struct CachedVideoSegments {
    epoch: u64,
    fingerprint: (i64, String, i64, i64),
    dim: usize,
    last_used: AtomicU64,
    last_used_at: Mutex<Instant>,
    /// 与 `sq8` 按行一一对应：`(asset_id, segment_idx, start_ms, end_ms)`
    meta: Vec<(String, i64, u64, u64)>,
    /// 按 `asset_id` 索引到 `meta`/`sq8` 行下标，供秒级跳转零 SQL 直查
    by_asset: HashMap<String, Vec<usize>>,
    sq8: Sq8Matrix,
}

static VIDEO_SEG_CACHE: OnceLock<Mutex<HashMap<String, Arc<CachedVideoSegments>>>> =
    OnceLock::new();
static VIDEO_LOADING_LOCKS: OnceLock<Mutex<HashMap<String, Arc<Mutex<()>>>>> = OnceLock::new();

pub fn clear_cache() {
    VIDEO_SEG_EPOCH.fetch_add(1, Ordering::SeqCst);
    if let Some(cache) = VIDEO_SEG_CACHE.get() {
        cache.lock().unwrap_or_else(|e| e.into_inner()).clear();
    }
}

pub fn clear_video_segment_cache() {
    clear_cache();
}

pub fn evict_idle_video_segment_caches(ttl: Duration) -> usize {
    let Some(cache) = VIDEO_SEG_CACHE.get() else {
        return 0;
    };
    let now = Instant::now();
    let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
    let before = guard.len();
    guard.retain(|_, entry| {
        let last = *entry.last_used_at.lock().unwrap_or_else(|e| e.into_inner());
        now.saturating_duration_since(last) < ttl
    });
    before - guard.len()
}

fn db_cache_key(conn: &Connection, library_id: &str) -> Option<String> {
    let db_file = conn.path().unwrap_or("");
    if db_file.is_empty() || db_file == ":memory:" {
        return None;
    }
    Some(format!("{db_file}::{library_id}"))
}

fn singleflight_lock(cache_key: &str) -> Arc<Mutex<()>> {
    let locks = VIDEO_LOADING_LOCKS.get_or_init(|| Mutex::new(HashMap::new()));
    let mut guard = locks.lock().unwrap_or_else(|e| e.into_inner());
    Arc::clone(
        guard
            .entry(cache_key.to_string())
            .or_insert_with(|| Arc::new(Mutex::new(()))),
    )
}

#[inline]
fn touch_entry(entry: &CachedVideoSegments) {
    entry
        .last_used
        .store(VIDEO_LRU_TICK.fetch_add(1, Ordering::Relaxed), Ordering::Relaxed);
    *entry.last_used_at.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now();
}

fn current_fingerprint(conn: &Connection, library_id: &str) -> Result<(i64, String, i64, i64)> {
    let mut seg_stmt = conn.prepare_cached(
        "SELECT COUNT(*), COALESCE(MAX(s.updated_at), '')
         FROM analysis_video_segments s
         WHERE s.vector_blob IS NOT NULL
           AND s.library_id IN (
               SELECT ?1
               UNION ALL
               SELECT l.library_id FROM libraries l
               WHERE l.merge_state = 'merged_attached'
                 AND EXISTS (SELECT 1 FROM libraries p WHERE p.library_id = ?1 AND p.is_primary = 1)
           )",
    )?;
    let (cnt, max_ts): (i64, String) = seg_stmt.query_row([library_id], |r| Ok((r.get(0)?, r.get(1)?)))?;
    if cnt == 0 {
        return Ok((0, String::new(), 0, 0));
    }
    let mut vis_stmt = conn.prepare_cached(
        "SELECT
           COALESCE(SUM(CASE WHEN a.is_deleted = 0 AND a.vault_state = 'none' THEN 1 ELSE 0 END), 0),
           COALESCE(SUM(CASE WHEN a.is_deleted != 0 OR a.vault_state != 'none' THEN 1 ELSE 0 END), 0)
         FROM logical_assets a
         WHERE a.media_kind = 'video'
           AND a.origin_library_id IN (
               SELECT ?1
               UNION ALL
               SELECT l.library_id FROM libraries l
               WHERE l.merge_state = 'merged_attached'
                 AND EXISTS (SELECT 1 FROM libraries p WHERE p.library_id = ?1 AND p.is_primary = 1)
           )",
    )?;
    let (visible_videos, hidden_videos): (i64, i64) =
        vis_stmt.query_row([library_id], |r| Ok((r.get(0)?, r.get(1)?)))?;
    Ok((cnt, max_ts, visible_videos, hidden_videos))
}

fn load_segment_matrix(
    conn: &Connection,
    library_id: &str,
    expected_dim: usize,
    est_rows: usize,
) -> Result<(Vec<(String, i64, u64, u64)>, Sq8Matrix)> {
    let mut stmt = conn.prepare_cached(
        "SELECT s.asset_id, s.segment_idx, s.start_ms, s.end_ms, s.vector_blob
         FROM analysis_video_segments s
         JOIN logical_assets a ON a.asset_id = s.asset_id
         WHERE s.vector_blob IS NOT NULL
           AND a.is_deleted = 0
           AND a.vault_state = 'none'
           AND a.origin_library_id IN (
               SELECT ?1
               UNION ALL
               SELECT l.library_id FROM libraries l
               WHERE l.merge_state = 'merged_attached'
                 AND EXISTS (SELECT 1 FROM libraries p WHERE p.library_id = ?1 AND p.is_primary = 1)
           )",
    )?;
    let expected_bytes = expected_dim * 4;
    let mut meta = Vec::with_capacity(est_rows);
    let mut sq8 = Sq8Matrix::new(expected_dim, est_rows);
    let mut scratch = Vec::with_capacity(expected_dim);
    let mut rows = stmt.query([library_id])?;
    while let Some(row) = rows.next()? {
        let blob = row.get_ref(4)?.as_blob()?;
        if blob.len() != expected_bytes {
            continue;
        }
        let aid: String = row.get(0)?;
        let seg_idx = row.get::<_, i64>(1)?;
        let start_ms = row.get::<_, i64>(2)?.max(0) as u64;
        let end_ms = row.get::<_, i64>(3)?.max(0) as u64;
        meta.push((aid, seg_idx, start_ms, end_ms));
        sq8.push_blob(blob, &mut scratch);
    }
    Ok((meta, sq8))
}

fn build_asset_index(meta: &[(String, i64, u64, u64)]) -> HashMap<String, Vec<usize>> {
    let mut map: HashMap<String, Vec<usize>> = HashMap::new();
    for (idx, (aid, _, _, _)) in meta.iter().enumerate() {
        map.entry(aid.clone()).or_default().push(idx);
    }
    map
}

fn get_or_load_segments(
    conn: &Connection,
    library_id: &str,
    dim: usize,
) -> Result<Option<Arc<CachedVideoSegments>>> {
    let fast_epoch = VIDEO_SEG_EPOCH.load(Ordering::SeqCst);
    let fast_fp = current_fingerprint(conn, library_id)?;
    if fast_fp.0 == 0 {
        return Ok(None);
    }
    let Some(cache_key) = db_cache_key(conn, library_id) else {
        let (meta, sq8) = load_segment_matrix(conn, library_id, dim, fast_fp.0 as usize)?;
        let by_asset = build_asset_index(&meta);
        return Ok(Some(Arc::new(CachedVideoSegments {
            epoch: fast_epoch,
            fingerprint: fast_fp,
            dim,
            last_used: AtomicU64::new(VIDEO_LRU_TICK.fetch_add(1, Ordering::Relaxed)),
            last_used_at: Mutex::new(Instant::now()),
            meta,
            by_asset,
            sq8,
        })));
    };
    let cache = VIDEO_SEG_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    {
        let guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hit) = guard
            .get(&cache_key)
            .filter(|c| c.epoch == fast_epoch && c.fingerprint == fast_fp && c.dim == dim)
        {
            touch_entry(hit);
            return Ok(Some(Arc::clone(hit)));
        }
    }

    let sf_lock = singleflight_lock(&cache_key);
    let _sf_guard = sf_lock.lock().unwrap_or_else(|e| e.into_inner());
    let cur_epoch = VIDEO_SEG_EPOCH.load(Ordering::SeqCst);
    let fp = current_fingerprint(conn, library_id)?;
    if fp.0 == 0 {
        return Ok(None);
    }
    {
        let guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hit) = guard
            .get(&cache_key)
            .filter(|c| c.epoch == cur_epoch && c.fingerprint == fp && c.dim == dim)
        {
            touch_entry(hit);
            return Ok(Some(Arc::clone(hit)));
        }
    }

    let (meta, sq8) = load_segment_matrix(conn, library_id, dim, fp.0.max(0) as usize)?;
    let by_asset = build_asset_index(&meta);
    let entry = Arc::new(CachedVideoSegments {
        epoch: cur_epoch,
        fingerprint: fp,
        dim,
        last_used: AtomicU64::new(VIDEO_LRU_TICK.fetch_add(1, Ordering::Relaxed)),
        last_used_at: Mutex::new(Instant::now()),
        meta,
        by_asset,
        sq8,
    });
    if VIDEO_SEG_EPOCH.load(Ordering::SeqCst) == cur_epoch {
        let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        if guard.len() >= 4 && !guard.contains_key(&cache_key) {
            if let Some(oldest) = guard
                .iter()
                .min_by_key(|(_, v)| v.last_used.load(Ordering::Relaxed))
                .map(|(k, _)| k.clone())
            {
                guard.remove(&oldest);
            }
        }
        guard.insert(cache_key, Arc::clone(&entry));
    }
    Ok(Some(entry))
}

/// 将视频分段 Max-Pool 最高余弦分与资产级均值向量 Top-K 融合：
/// 任何视频只要存在单一高匹配分段，即可取 `max(mean_score, max_segment_score)` 参与召回与排序。
/// 阶段一使用 SQ8 紧致矩阵 + `vDSP` 粗筛，阶段二回表精确 `f32` 重排。
pub fn merge_video_segment_max_pool(
    conn: &Connection,
    library_id: &str,
    query_vec: &[f32],
    min_score: f32,
    top_k: usize,
    mut asset_ranked: Vec<(String, f32)>,
) -> Result<Vec<(String, f32)>> {
    if top_k == 0 || query_vec.is_empty() {
        return Ok(asset_ranked);
    }
    let dim = query_vec.len();
    let Some(entry) = get_or_load_segments(conn, library_id, dim)? else {
        return Ok(asset_ranked);
    };
    if entry.meta.is_empty() {
        return Ok(asset_ranked);
    }

    let query_sum: f32 = query_vec.iter().copied().sum();
    let query_norm = dot_product(query_vec, query_vec).sqrt();
    let margin = if query_norm.is_finite() {
        (0.02 * query_norm).max(1e-4)
    } else {
        0.0
    };
    let coarse_floor = min_score - margin;
    let mut scratch = vec![0.0f32; dim];

    let mut best_by_asset: HashMap<&str, (i64, f32)> = HashMap::new();
    for (idx, (aid, seg_idx, _, _)) in entry.meta.iter().enumerate() {
        let score = entry.sq8.dot_row(idx, query_vec, query_sum, &mut scratch);
        if score >= coarse_floor {
            best_by_asset
                .entry(aid.as_str())
                .and_modify(|cur| {
                    if score > cur.1 {
                        *cur = (*seg_idx, score);
                    }
                })
                .or_insert((*seg_idx, score));
        }
    }
    if best_by_asset.is_empty() {
        return Ok(asset_ranked);
    }

    let mut coarse: Vec<(&str, i64, f32)> = best_by_asset
        .into_iter()
        .map(|(aid, (seg_idx, s))| (aid, seg_idx, s))
        .collect();
    coarse.sort_by(|a, b| b.2.total_cmp(&a.2).then_with(|| a.0.cmp(b.0)));
    coarse.truncate(top_k.saturating_mul(2).max(32));

    let reranked = rerank_segments_exact(conn, query_vec, min_score, &coarse, &mut scratch)?;
    if reranked.is_empty() {
        return Ok(asset_ranked);
    }

    let mut merged: HashMap<String, f32> = asset_ranked.drain(..).collect();
    for (aid, seg_score) in reranked {
        merged
            .entry(aid)
            .and_modify(|cur| {
                if seg_score > *cur {
                    *cur = seg_score;
                }
            })
            .or_insert(seg_score);
    }
    let mut combined: Vec<(String, f32)> = merged.into_iter().collect();
    combined.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    combined.truncate(top_k);
    Ok(combined)
}

fn rerank_segments_exact(
    conn: &Connection,
    query_vec: &[f32],
    min_score: f32,
    candidates: &[(&str, i64, f32)],
    buf: &mut Vec<f32>,
) -> Result<Vec<(String, f32)>> {
    if candidates.is_empty() {
        return Ok(Vec::new());
    }
    let expected_bytes = query_vec.len() * 4;
    let pairs: Vec<(&str, i64)> = candidates.iter().map(|&(aid, seg_idx, _)| (aid, seg_idx)).collect();
    let pairs_json = serde_json::to_string(&pairs)?;
    let mut stmt = conn.prepare_cached(
        "WITH cand(asset_id, segment_idx) AS (
             SELECT json_extract(value, '$[0]'), json_extract(value, '$[1]')
             FROM json_each(?1)
         )
         SELECT s.asset_id, s.vector_blob
         FROM cand
         JOIN analysis_video_segments s
           ON s.asset_id = cand.asset_id AND s.segment_idx = cand.segment_idx
         JOIN logical_assets a ON a.asset_id = s.asset_id
         WHERE a.is_deleted = 0 AND a.vault_state = 'none' AND s.vector_blob IS NOT NULL",
    )?;
    let mut out = Vec::with_capacity(candidates.len());
    let mut rows = stmt.query([pairs_json])?;
    while let Some(row) = rows.next()? {
        let blob = row.get_ref(1)?.as_blob()?;
        if blob.len() != expected_bytes {
            continue;
        }
        buf.clear();
        buf.extend(blob.chunks_exact(4).map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]])));
        let score = dot_product(query_vec, buf);
        if score >= min_score {
            out.push((row.get::<_, String>(0)?, score));
        }
    }
    Ok(out)
}

fn asset_is_visible(conn: &Connection, asset_id: &str) -> bool {
    conn.prepare_cached(
        "SELECT 1 FROM logical_assets WHERE asset_id = ?1 AND is_deleted = 0 AND vault_state = 'none'",
    )
    .and_then(|mut s| s.exists([asset_id]))
    .unwrap_or(false)
}

fn best_hit_in_entry(
    entry: &CachedVideoSegments,
    asset_id: &str,
    query_vec: &[f32],
    query_sum: f32,
    min_score: f32,
    scratch: &mut [f32],
) -> Option<(u64, u64, f32)> {
    let rows = entry.by_asset.get(asset_id)?;
    let mut best: Option<(u64, u64, f32)> = None;
    for &idx in rows {
        let (_, _, start_ms, end_ms) = entry.meta[idx];
        let score = entry.sq8.dot_row(idx, query_vec, query_sum, scratch);
        if score >= min_score && best.as_ref().is_none_or(|b| score > b.2) {
            best = Some((start_ms, end_ms, score));
        }
    }
    best
}

/// 验证库级指纹新鲜度与资产可见性后，直接从进程内缓存读取单条视频的最佳语义分段跳转点。
pub fn best_cached_segment_for_lib(
    conn: &Connection,
    library_id: &str,
    asset_id: &str,
    query: &[f32],
) -> Option<VideoSegmentHit> {
    if query.is_empty() || !asset_is_visible(conn, asset_id) {
        return None;
    }
    let cache_key = db_cache_key(conn, library_id)?;
    let cur_epoch = VIDEO_SEG_EPOCH.load(Ordering::SeqCst);
    let fp = current_fingerprint(conn, library_id).ok()?;
    let entry = {
        let cache = VIDEO_SEG_CACHE.get()?;
        let guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .get(&cache_key)
            .filter(|v| v.epoch == cur_epoch && v.dim == query.len() && v.fingerprint == fp)
            .map(Arc::clone)?
    };
    touch_entry(&entry);
    let query_sum: f32 = query.iter().copied().sum();
    let mut scratch = vec![0.0f32; query.len()];
    best_hit_in_entry(&entry, asset_id, query, query_sum, DEFAULT_MIN_SEGMENT_SCORE, &mut scratch)
        .map(|(start_ms, end_ms, score)| VideoSegmentHit { start_ms, end_ms, score })
}

pub(crate) fn best_cached_segments_for_lib_batch(
    conn: &Connection,
    library_id: &str,
    asset_ids: &[String],
    query: &[f32],
    min_score: f32,
) -> Option<HashMap<String, VideoSegmentHit>> {
    if query.is_empty() || asset_ids.is_empty() {
        return Some(HashMap::new());
    }
    let cache_key = db_cache_key(conn, library_id)?;
    let cur_epoch = VIDEO_SEG_EPOCH.load(Ordering::SeqCst);
    let fp = current_fingerprint(conn, library_id).ok()?;
    let entry = {
        let cache = VIDEO_SEG_CACHE.get()?;
        let guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .get(&cache_key)
            .filter(|v| v.epoch == cur_epoch && v.dim == query.len() && v.fingerprint == fp)
            .map(Arc::clone)?
    };
    touch_entry(&entry);
    let query_sum: f32 = query.iter().copied().sum();
    let mut scratch = vec![0.0f32; query.len()];
    let mut out = HashMap::new();
    for aid in asset_ids {
        if let Some((start_ms, end_ms, score)) =
            best_hit_in_entry(&entry, aid, query, query_sum, min_score, &mut scratch)
        {
            out.insert(aid.clone(), VideoSegmentHit { start_ms, end_ms, score });
        }
    }
    Some(out)
}

/// 命中进程内分段矩阵缓存时，零 SQL 直接定位某条视频的最佳语义跳转片段 `[start_ms, end_ms]`。
pub fn best_cached_segment(
    conn: &Connection,
    asset_id: &str,
    query_vec: &[f32],
    min_score: f32,
) -> Option<Option<(u64, u64, f32)>> {
    if query_vec.is_empty() {
        return None;
    }
    if !asset_is_visible(conn, asset_id) {
        return Some(None);
    }
    let db_file = conn.path().filter(|p| !p.is_empty() && *p != ":memory:")?;
    let dim = query_vec.len();
    let prefix = format!("{db_file}::");
    let cur_epoch = VIDEO_SEG_EPOCH.load(Ordering::SeqCst);
    let (lib_id, entry) = {
        let cache = VIDEO_SEG_CACHE.get()?;
        let guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .iter()
            .find(|(k, v)| {
                k.starts_with(&prefix)
                    && v.epoch == cur_epoch
                    && v.dim == dim
                    && v.by_asset.contains_key(asset_id)
            })
            .and_then(|(k, v)| Some((k.strip_prefix(&prefix)?.to_string(), Arc::clone(v))))?
    };
    let fp = current_fingerprint(conn, &lib_id).ok()?;
    if fp != entry.fingerprint {
        return None;
    }
    touch_entry(&entry);
    let query_sum: f32 = query_vec.iter().copied().sum();
    let mut scratch = vec![0.0f32; dim];
    Some(best_hit_in_entry(&entry, asset_id, query_vec, query_sum, min_score, &mut scratch))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Database;
    use crate::siglip2_vectors::{encode_f32_blob, search_vectors_with_stats, SIGLIP2_MODEL_NAME};
    use rusqlite::params;

    #[test]
    fn video_segment_max_pool_rescues_diluted_long_video_and_blocks_vault() {
        let db = Database::open(std::path::Path::new(":memory:")).unwrap();
        db.insert_library("lib-1", "test").unwrap();
        let now = Database::now();
        for (aid, vault_state) in [("vid-highlight", "none"), ("vid-vault", "encrypted_vault")] {
            db.conn
                .execute(
                    "INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename, imported_at, vault_state, updated_at)
                     VALUES(?1, 'lib-1', 'video', ?2, ?3, ?4, ?3)",
                    params![aid, format!("{aid}.mov"), now, vault_state],
                )
                .unwrap();
            let diluted_mean = encode_f32_blob(&[0.01f32, 0.9999, 0.0, 0.0]);
            db.conn
                .execute(
                    "INSERT INTO analysis_semantic_vectors(asset_id, library_id, model_name, dim, vector_blob, updated_at)
                     VALUES(?1, 'lib-1', ?2, 4, ?3, ?4)",
                    params![aid, SIGLIP2_MODEL_NAME, diluted_mean, now],
                )
                .unwrap();
            for idx in 0..6 {
                let seg_vec = if idx == 4 {
                    encode_f32_blob(&[0.98f32, 0.199, 0.0, 0.0])
                } else {
                    encode_f32_blob(&[-0.15f32, 0.988, 0.0, 0.0])
                };
                db.conn
                    .execute(
                        "INSERT INTO analysis_video_segments(
                            asset_id, segment_idx, library_id, start_ms, end_ms, keyframe_ms,
                            sharpness_score, has_audio_activity, ocr_text, objects_json, vector_blob, updated_at
                         ) VALUES(?1, ?2, 'lib-1', ?3, ?4, ?3, 120.0, 0, '', '[]', ?5, ?6)",
                        params![aid, idx as i64, idx * 5000, (idx + 1) * 5000, seg_vec, now],
                    )
                    .unwrap();
            }
        }

        let query = [1.0f32, 0.0, 0.0, 0.0];
        let (hits, _, _) = search_vectors_with_stats(&db.conn, "lib-1", &query, 0.055, 10).unwrap();
        assert_eq!(hits.len(), 1, "仅应召回可见高光视频，Vault 视频必须严格隔离");
        assert_eq!(hits[0].0, "vid-highlight");
        assert!(hits[0].1 > 0.95, "应取高光分段 Max-Pool 分数而非稀释均值: got {}", hits[0].1);
    }

    #[test]
    fn best_cached_segment_for_lib_respects_vault_and_idle_eviction() {
        let dir = tempfile::tempdir().unwrap();
        let db = Database::open(&dir.path().join("vseg.sqlite")).unwrap();
        db.insert_library("lib-v", "vid").unwrap();
        let now = Database::now();
        db.conn.execute(
            "INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename, imported_at, vault_state, updated_at)
             VALUES('v1', 'lib-v', 'video', 'v1.mov', ?1, 'none', ?1)",
            [&now],
        ).unwrap();
        let seg_vec = encode_f32_blob(&[1.0f32, 0.0, 0.0, 0.0]);
        db.conn.execute(
            "INSERT INTO analysis_video_segments(
                asset_id, segment_idx, library_id, start_ms, end_ms, keyframe_ms,
                sharpness_score, has_audio_activity, ocr_text, objects_json, vector_blob, updated_at
             ) VALUES('v1', 2, 'lib-v', 10000, 15000, 10000, 100.0, 0, '', '[]', ?1, ?2)",
            params![seg_vec, now],
        ).unwrap();

        let q = [1.0f32, 0.0, 0.0, 0.0];
        let _ = merge_video_segment_max_pool(&db.conn, "lib-v", &q, 0.05, 5, Vec::new()).unwrap();
        let hit = best_cached_segment_for_lib(&db.conn, "lib-v", "v1", &q).unwrap();
        assert_eq!(hit.start_ms, 10000);
        assert_eq!(hit.end_ms, 15000);

        // Moving video to vault immediately blocks cached timestamp jumps.
        db.conn.execute("UPDATE logical_assets SET vault_state = 'encrypted_vault' WHERE asset_id = 'v1'", []).unwrap();
        assert!(best_cached_segment_for_lib(&db.conn, "lib-v", "v1", &q).is_none());
        assert_eq!(best_cached_segment(&db.conn, "v1", &q, 0.05), Some(None));

        // Restore and test idle eviction.
        db.conn.execute("UPDATE logical_assets SET vault_state = 'none' WHERE asset_id = 'v1'", []).unwrap();
        std::thread::sleep(Duration::from_millis(12));
        assert!(evict_idle_video_segment_caches(Duration::from_millis(5)) >= 1);
        assert!(best_cached_segment_for_lib(&db.conn, "lib-v", "v1", &q).is_none());
    }
}
