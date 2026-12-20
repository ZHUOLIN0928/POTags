//! 进程内视频分段语义向量矩阵缓存与多段 Max-Pool 检索。
//! 解决长视频因全片向量算术平均导致短时高光画面（如 5 秒烟花/宠物/文字）被其余画面稀释漏召回的问题。
use crate::siglip2_vectors::dot_product;
use anyhow::Result;
use rusqlite::Connection;
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc, Mutex, OnceLock,
    },
};

static VIDEO_LRU_TICK: AtomicU64 = AtomicU64::new(1);

struct CachedVideoSegments {
    fingerprint: (i64, String, i64),
    dim: usize,
    last_used: AtomicU64,
    /// 与 `matrix` 按行一一对应：`(asset_id, start_ms, end_ms)`
    meta: Vec<(String, u64, u64)>,
    /// 按 `asset_id` 索引到 `meta`/`matrix` 行下标，供秒级跳转零 SQL 直查
    by_asset: HashMap<String, Vec<usize>>,
    matrix: Vec<f32>,
}

static VIDEO_SEG_CACHE: OnceLock<Mutex<HashMap<String, Arc<CachedVideoSegments>>>> =
    OnceLock::new();

pub fn clear_cache() {
    if let Some(cache) = VIDEO_SEG_CACHE.get() {
        cache.lock().unwrap_or_else(|e| e.into_inner()).clear();
    }
}

pub fn clear_video_segment_cache() {
    clear_cache();
}

fn db_cache_key(conn: &Connection, library_id: &str) -> Option<String> {
    let db_file = conn.path().unwrap_or("");
    if db_file.is_empty() || db_file == ":memory:" {
        return None;
    }
    Some(format!("{db_file}::{library_id}"))
}

fn current_fingerprint(conn: &Connection, library_id: &str) -> Result<(i64, String, i64)> {
    let (cnt, max_ts): (i64, String) = conn.query_row(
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
        [library_id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    if cnt == 0 {
        return Ok((0, String::new(), 0));
    }
    let visible_videos: i64 = conn.query_row(
        "SELECT COUNT(*) FROM logical_assets a
         WHERE a.media_kind = 'video' AND a.is_deleted = 0 AND a.vault_state = 'none'
           AND a.origin_library_id IN (
               SELECT ?1
               UNION ALL
               SELECT l.library_id FROM libraries l
               WHERE l.merge_state = 'merged_attached'
                 AND EXISTS (SELECT 1 FROM libraries p WHERE p.library_id = ?1 AND p.is_primary = 1)
           )",
        [library_id],
        |r| r.get(0),
    )?;
    Ok((cnt, max_ts, visible_videos))
}

fn load_segment_matrix(
    conn: &Connection,
    library_id: &str,
    expected_dim: usize,
    est_rows: usize,
) -> Result<(Vec<(String, u64, u64)>, Vec<f32>)> {
    let mut stmt = conn.prepare_cached(
        "SELECT s.asset_id, s.start_ms, s.end_ms, s.vector_blob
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
    let mut matrix = Vec::with_capacity(est_rows.saturating_mul(expected_dim));
    let mut rows = stmt.query([library_id])?;
    while let Some(row) = rows.next()? {
        let blob = row.get_ref(3)?.as_blob()?;
        if blob.len() != expected_bytes {
            continue;
        }
        let aid: String = row.get(0)?;
        let start_ms = row.get::<_, i64>(1)?.max(0) as u64;
        let end_ms = row.get::<_, i64>(2)?.max(0) as u64;
        meta.push((aid, start_ms, end_ms));
        for chunk in blob.chunks_exact(4) {
            matrix.push(f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
        }
    }
    Ok((meta, matrix))
}

fn build_asset_index(meta: &[(String, u64, u64)]) -> HashMap<String, Vec<usize>> {
    let mut map: HashMap<String, Vec<usize>> = HashMap::new();
    for (idx, (aid, _, _)) in meta.iter().enumerate() {
        map.entry(aid.clone()).or_default().push(idx);
    }
    map
}

fn get_or_load_segments(
    conn: &Connection,
    library_id: &str,
    dim: usize,
) -> Result<Option<Arc<CachedVideoSegments>>> {
    let fp = current_fingerprint(conn, library_id)?;
    if fp.0 == 0 {
        return Ok(None);
    }
    let Some(cache_key) = db_cache_key(conn, library_id) else {
        let (meta, matrix) = load_segment_matrix(conn, library_id, dim, fp.0 as usize)?;
        let by_asset = build_asset_index(&meta);
        return Ok(Some(Arc::new(CachedVideoSegments {
            fingerprint: fp,
            dim,
            last_used: AtomicU64::new(VIDEO_LRU_TICK.fetch_add(1, Ordering::Relaxed)),
            meta,
            by_asset,
            matrix,
        })));
    };
    let cache = VIDEO_SEG_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    {
        let guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hit) = guard
            .get(&cache_key)
            .filter(|c| c.fingerprint == fp && c.dim == dim)
        {
            hit.last_used.store(VIDEO_LRU_TICK.fetch_add(1, Ordering::Relaxed), Ordering::Relaxed);
            return Ok(Some(Arc::clone(hit)));
        }
    }
    let (meta, matrix) = load_segment_matrix(conn, library_id, dim, fp.0.max(0) as usize)?;
    let by_asset = build_asset_index(&meta);
    let entry = Arc::new(CachedVideoSegments {
        fingerprint: fp,
        dim,
        last_used: AtomicU64::new(VIDEO_LRU_TICK.fetch_add(1, Ordering::Relaxed)),
        meta,
        by_asset,
        matrix,
    });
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
    Ok(Some(entry))
}

/// 将视频分段 Max-Pool 最高余弦分与资产级均值向量 Top-K 融合：
/// 任何视频只要存在单一高匹配分段，即可取 `max(mean_score, max_segment_score)` 参与召回与排序。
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

    let mut best_by_asset: HashMap<&str, f32> = HashMap::new();
    for ((aid, _, _), vec) in entry.meta.iter().zip(entry.matrix.chunks_exact(dim)) {
        let score = dot_product(query_vec, vec);
        if score >= min_score {
            best_by_asset
                .entry(aid.as_str())
                .and_modify(|cur| {
                    if score > *cur {
                        *cur = score;
                    }
                })
                .or_insert(score);
        }
    }
    if best_by_asset.is_empty() {
        return Ok(asset_ranked);
    }

    let mut merged: HashMap<String, f32> = asset_ranked.drain(..).collect();
    for (aid, seg_score) in best_by_asset {
        merged
            .entry(aid.to_string())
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

/// 命中进程内分段矩阵缓存时，零 SQL 直接定位某条视频的最佳语义跳转片段 `[start_ms, end_ms]`。
pub fn best_cached_segment(
    conn: &Connection,
    asset_id: &str,
    query_vec: &[f32],
    min_score: f32,
) -> Option<Option<(u64, u64, f32)>> {
    let db_file = conn.path().filter(|p| !p.is_empty() && *p != ":memory:")?;
    let dim = query_vec.len();
    let prefix = format!("{db_file}::");
    let entry = {
        let cache = VIDEO_SEG_CACHE.get()?;
        let guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .iter()
            .find(|(k, v)| k.starts_with(&prefix) && v.dim == dim && v.by_asset.contains_key(asset_id))
            .map(|(_, v)| Arc::clone(v))?
    };
    let rows = entry.by_asset.get(asset_id)?;
    let mut best: Option<(u64, u64, f32)> = None;
    for &idx in rows {
        let (_, start_ms, end_ms) = entry.meta[idx];
        let vec = &entry.matrix[idx * dim..(idx + 1) * dim];
        let score = dot_product(query_vec, vec);
        if score >= min_score && best.as_ref().is_none_or(|b| score > b.2) {
            best = Some((start_ms, end_ms, score));
        }
    }
    Some(best)
}

#[cfg(test)]
mod tests {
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
            // 平均向量被其余 5 段稀释，与目标查询 [1, 0, 0, 0] 点积为 0.01（低于 0.055 阈值）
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
}
