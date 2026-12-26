//! Storage operations on existing embeddings + epoch-versioned SQ8 in-memory cache with Accelerate vDSP acceleration.
mod sq8;

pub use sq8::{decode_f32_blob, dot_product, dot_product_le_bytes, encode_f32_blob};
pub(crate) use sq8::{decode_blob_into, scan_sq8_matrix, Sq8Matrix};

use anyhow::Result;
use rusqlite::{params, Connection};
use std::{
    collections::HashMap,
    sync::{
        atomic::{AtomicU64, Ordering as AtomicOrdering},
        Arc, Mutex, OnceLock,
    },
    time::{Duration, Instant},
};

pub const SIGLIP2_MODEL_NAME: &str = "siglip2_base_p16_224_int8";
static LRU_TICK: AtomicU64 = AtomicU64::new(1);
static VECTOR_CACHE_EPOCH: AtomicU64 = AtomicU64::new(1);
const LIB_SCOPE: &str = "(SELECT ?1 UNION ALL SELECT l.library_id FROM libraries l WHERE l.merge_state = 'merged_attached' AND EXISTS (SELECT 1 FROM libraries p WHERE p.library_id = ?1 AND p.is_primary = 1))";

struct CachedLibraryVectors {
    epoch: u64,
    fingerprint: (i64, String, i64, i64),
    dim: usize,
    last_used: AtomicU64,
    last_used_at: Mutex<Instant>,
    asset_ids: Vec<String>,
    sq8: Sq8Matrix,
}

static VECTOR_CACHE: OnceLock<Mutex<HashMap<String, Arc<CachedLibraryVectors>>>> = OnceLock::new();
static LOADING_LOCKS: OnceLock<Mutex<HashMap<String, Arc<Mutex<()>>>>> = OnceLock::new();

pub fn clear_vector_cache() {
    VECTOR_CACHE_EPOCH.fetch_add(1, AtomicOrdering::SeqCst);
    if let Some(cache) = VECTOR_CACHE.get() {
        cache.lock().unwrap_or_else(|e| e.into_inner()).clear();
    }
    crate::video_segment_vectors::clear_video_segment_cache();
}

pub fn invalidate_vector_cache() {
    clear_vector_cache();
}

pub fn evict_idle_vector_caches(ttl: Duration) -> usize {
    let Some(cache) = VECTOR_CACHE.get() else {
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
    (!db_file.is_empty() && db_file != ":memory:").then(|| format!("{db_file}::{library_id}"))
}

fn singleflight_lock(cache_key: &str) -> Arc<Mutex<()>> {
    let locks = LOADING_LOCKS.get_or_init(|| Mutex::new(HashMap::new()));
    let mut guard = locks.lock().unwrap_or_else(|e| e.into_inner());
    Arc::clone(
        guard
            .entry(cache_key.to_string())
            .or_insert_with(|| Arc::new(Mutex::new(()))),
    )
}

fn current_fingerprint(conn: &Connection, library_id: &str) -> Result<(i64, String, i64, i64)> {
    let vec_sql = format!(
        "SELECT COUNT(*), COALESCE(MAX(v.updated_at), '') FROM analysis_semantic_vectors v
         WHERE v.model_name = ?2 AND v.library_id IN {LIB_SCOPE}"
    );
    let mut vec_stmt = conn.prepare_cached(&vec_sql)?;
    let (cnt, max_ts): (i64, String) = vec_stmt.query_row(
        params![library_id, SIGLIP2_MODEL_NAME],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let vis_sql = format!(
        "SELECT
           COALESCE(SUM(CASE WHEN a.is_deleted = 0 AND a.vault_state = 'none' THEN 1 ELSE 0 END), 0),
           COALESCE(SUM(CASE WHEN a.is_deleted != 0 OR a.vault_state != 'none' THEN 1 ELSE 0 END), 0)
         FROM logical_assets a
         WHERE a.origin_library_id IN {LIB_SCOPE}"
    );
    let mut vis_stmt = conn.prepare_cached(&vis_sql)?;
    let (visible_cnt, hidden_cnt): (i64, i64) = vis_stmt.query_row([library_id], |r| {
        Ok((r.get(0)?, r.get(1)?))
    })?;
    Ok((cnt, max_ts, visible_cnt, hidden_cnt))
}

fn load_library_matrix(
    conn: &Connection,
    library_id: &str,
    expected_dim: usize,
    est_rows: usize,
) -> Result<(Vec<String>, Sq8Matrix)> {
    let sql = format!(
        "SELECT v.asset_id, v.vector_blob FROM analysis_semantic_vectors v
         JOIN logical_assets a ON a.asset_id = v.asset_id
         WHERE v.model_name = ?2 AND a.is_deleted = 0 AND a.vault_state = 'none'
           AND a.origin_library_id IN {LIB_SCOPE}"
    );
    let mut stmt = conn.prepare_cached(&sql)?;
    let mut ids = Vec::with_capacity(est_rows);
    let mut sq8 = Sq8Matrix::new(expected_dim, est_rows);
    let mut scratch = Vec::with_capacity(expected_dim);
    let expected_bytes = expected_dim * 4;
    let mut rows = stmt.query(params![library_id, SIGLIP2_MODEL_NAME])?;
    while let Some(row) = rows.next()? {
        let blob = row.get_ref(1)?.as_blob()?;
        if blob.len() != expected_bytes {
            continue;
        }
        ids.push(row.get::<_, String>(0)?);
        sq8.push_blob(blob, &mut scratch);
    }
    Ok((ids, sq8))
}

#[inline]
fn touch_entry(entry: &CachedLibraryVectors) {
    entry.last_used.store(
        LRU_TICK.fetch_add(1, AtomicOrdering::Relaxed),
        AtomicOrdering::Relaxed,
    );
    *entry.last_used_at.lock().unwrap_or_else(|e| e.into_inner()) = Instant::now();
}

fn try_incremental_append(
    conn: &Connection,
    library_id: &str,
    dim: usize,
    cur_epoch: u64,
    fp: &(i64, String, i64, i64),
    old: &CachedLibraryVectors,
) -> Result<Option<CachedLibraryVectors>> {
    let delta_vec = fp.0 - old.fingerprint.0;
    let delta_vis = fp.2 - old.fingerprint.2;
    if old.epoch != cur_epoch
        || old.dim != dim
        || fp.3 != old.fingerprint.3
        || delta_vec <= 0
        || delta_vis < 0
        || fp.1 < old.fingerprint.1
        || (delta_vec as usize) > (old.asset_ids.len() / 4).max(128)
    {
        return Ok(None);
    }

    let old_idx: HashMap<&str, usize> = old
        .asset_ids
        .iter()
        .enumerate()
        .map(|(i, id)| (id.as_str(), i))
        .collect();
    let mut new_idx: HashMap<String, usize> = HashMap::new();
    let mut asset_ids = old.asset_ids.clone();
    let mut sq8 = old.sq8.clone();
    let mut scratch = Vec::with_capacity(dim);
    let expected_bytes = dim * 4;
    let inc_sql = format!(
        "SELECT v.asset_id, v.vector_blob FROM analysis_semantic_vectors v
         JOIN logical_assets a ON a.asset_id = v.asset_id
         WHERE v.model_name = ?2 AND v.updated_at >= ?3
           AND a.is_deleted = 0 AND a.vault_state = 'none'
           AND a.origin_library_id IN {LIB_SCOPE}"
    );
    let mut stmt = conn.prepare_cached(&inc_sql)?;
    let mut rows = stmt.query(params![library_id, SIGLIP2_MODEL_NAME, old.fingerprint.1])?;
    while let Some(row) = rows.next()? {
        let blob = row.get_ref(1)?.as_blob()?;
        if blob.len() != expected_bytes {
            continue;
        }
        let aid: String = row.get(0)?;
        if let Some(&idx) = old_idx.get(aid.as_str()).or_else(|| new_idx.get(&aid)) {
            sq8.set_blob(idx, blob, &mut scratch);
        } else {
            let idx = asset_ids.len();
            new_idx.insert(aid.clone(), idx);
            asset_ids.push(aid);
            sq8.push_blob(blob, &mut scratch);
        }
    }
    if asset_ids.len() as i64 > fp.0 {
        return Ok(None);
    }
    Ok(Some(CachedLibraryVectors {
        epoch: cur_epoch,
        fingerprint: fp.clone(),
        dim,
        last_used: AtomicU64::new(LRU_TICK.fetch_add(1, AtomicOrdering::Relaxed)),
        last_used_at: Mutex::new(Instant::now()),
        asset_ids,
        sq8,
    }))
}

fn get_or_load_cached(
    conn: &Connection,
    library_id: &str,
    dim: usize,
) -> Result<Option<Arc<CachedLibraryVectors>>> {
    let Some(cache_key) = db_cache_key(conn, library_id) else {
        return Ok(None);
    };
    let cache = VECTOR_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let fast_epoch = VECTOR_CACHE_EPOCH.load(AtomicOrdering::SeqCst);
    let fast_fp = current_fingerprint(conn, library_id)?;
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
    let cur_epoch = VECTOR_CACHE_EPOCH.load(AtomicOrdering::SeqCst);
    let fp = current_fingerprint(conn, library_id)?;
    let prev = {
        let guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hit) = guard
            .get(&cache_key)
            .filter(|c| c.epoch == cur_epoch && c.fingerprint == fp && c.dim == dim)
        {
            touch_entry(hit);
            return Ok(Some(Arc::clone(hit)));
        }
        guard.get(&cache_key).cloned()
    };

    let built = match prev
        .as_deref()
        .and_then(|old| try_incremental_append(conn, library_id, dim, cur_epoch, &fp, old).transpose())
        .transpose()?
    {
        Some(inc) => inc,
        None => {
            let (asset_ids, sq8) = load_library_matrix(conn, library_id, dim, fp.0.max(0) as usize)?;
            CachedLibraryVectors {
                epoch: cur_epoch,
                fingerprint: fp,
                dim,
                last_used: AtomicU64::new(LRU_TICK.fetch_add(1, AtomicOrdering::Relaxed)),
                last_used_at: Mutex::new(Instant::now()),
                asset_ids,
                sq8,
            }
        }
    };
    let entry = Arc::new(built);
    if VECTOR_CACHE_EPOCH.load(AtomicOrdering::SeqCst) == cur_epoch {
        let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        if guard.len() >= 4 && !guard.contains_key(&cache_key) {
            if let Some(k) = guard
                .iter()
                .min_by_key(|(_, v)| v.last_used.load(AtomicOrdering::Relaxed))
                .map(|(k, _)| k.clone())
            {
                guard.remove(&k);
            }
        }
        guard.insert(cache_key, Arc::clone(&entry));
    }
    Ok(Some(entry))
}

/// 共享给个人原型等模块复用进程内 SQ8 紧致矩阵（零 SQLite 重读、复用单个解码缓冲）。
pub fn scan_library_vectors<F>(
    conn: &Connection,
    library_id: &str,
    dim: usize,
    mut visitor: F,
) -> Result<()>
where
    F: FnMut(&str, &[f32]),
{
    if dim == 0 {
        return Ok(());
    }
    let mut buf = vec![0.0f32; dim];
    let owned;
    let cached = get_or_load_cached(conn, library_id, dim)?;
    let (asset_ids, sq8) = match cached.as_deref() {
        Some(entry) => (entry.asset_ids.as_slice(), &entry.sq8),
        None => {
            owned = load_library_matrix(conn, library_id, dim, 64)?;
            (owned.0.as_slice(), &owned.1)
        }
    };
    for (idx, aid) in asset_ids.iter().enumerate() {
        sq8.dequantize_row(idx, &mut buf);
        visitor(aid, &buf);
    }
    Ok(())
}

/// 使用 SQ8 + `vDSP` 直接对单个或多个查询向量计算内积，避免逐行反量化成 `Vec<f32>` 后再标量点积。
pub(crate) fn scan_library_sq8_multi_dots<F>(
    conn: &Connection,
    library_id: &str,
    queries: &[&[f32]],
    mut visitor: F,
) -> Result<()>
where
    F: FnMut(&str, &[f32]),
{
    let Some(first) = queries.first() else {
        return Ok(());
    };
    let dim = first.len();
    if dim == 0 {
        return Ok(());
    }
    let cached = get_or_load_cached(conn, library_id, dim)?;
    let owned;
    let (asset_ids, sq8) = match cached.as_deref() {
        Some(entry) => (entry.asset_ids.as_slice(), &entry.sq8),
        None => {
            owned = load_library_matrix(conn, library_id, dim, 64)?;
            (owned.0.as_slice(), &owned.1)
        }
    };
    let query_sums: Vec<f32> = queries.iter().map(|q| q.iter().copied().sum()).collect();
    let mut scratch = vec![0.0f32; dim];
    let mut scores = vec![0.0f32; queries.len()];
    for (idx, aid) in asset_ids.iter().enumerate() {
        for (qi, q) in queries.iter().enumerate() {
            scores[qi] = if q.len() == dim {
                sq8.dot_row(idx, q, query_sums[qi], &mut scratch)
            } else {
                0.0
            };
        }
        visitor(aid, &scores);
    }
    Ok(())
}

/// SQ8 + `vDSP` 两阶段语义检索：阶段一在紧致量化矩阵上粗筛并统计分布，阶段二回表精确 `f32` 重排。
pub fn search_vectors_with_stats(
    conn: &Connection,
    library_id: &str,
    query_vec: &[f32],
    min_score: f32,
    top_k: usize,
) -> Result<(Vec<(String, f32)>, f32, f32)> {
    if top_k == 0 || query_vec.is_empty() {
        return Ok((Vec::new(), 0.0, 0.0));
    }
    let dim = query_vec.len();
    let (coarse, mean, std_dev) = if let Some(entry) = get_or_load_cached(conn, library_id, dim)? {
        scan_sq8_matrix(&entry.asset_ids, &entry.sq8, query_vec, min_score, top_k)
    } else {
        let (asset_ids, sq8) = load_library_matrix(conn, library_id, dim, 64)?;
        scan_sq8_matrix(&asset_ids, &sq8, query_vec, min_score, top_k)
    };
    let ranked = rerank_exact_f32(conn, query_vec, min_score, top_k, &coarse)?;
    let merged = crate::video_segment_vectors::merge_video_segment_max_pool(
        conn,
        library_id,
        query_vec,
        min_score,
        top_k,
        ranked,
    )?;
    Ok((merged, mean, std_dev))
}

fn rerank_exact_f32(
    conn: &Connection,
    query_vec: &[f32],
    min_score: f32,
    top_k: usize,
    candidate_ids: &[String],
) -> Result<Vec<(String, f32)>> {
    if candidate_ids.is_empty() {
        return Ok(Vec::new());
    }
    let expected_bytes = query_vec.len() * 4;
    let mut buf = Vec::with_capacity(query_vec.len());
    let mut ranked = Vec::with_capacity(candidate_ids.len());
    let ids_json = serde_json::to_string(candidate_ids)?;
    let mut stmt = conn.prepare_cached(
        "SELECT v.asset_id, v.vector_blob
         FROM analysis_semantic_vectors v
         JOIN logical_assets a ON a.asset_id = v.asset_id
         WHERE v.model_name = ?1 AND a.is_deleted = 0 AND a.vault_state = 'none'
           AND v.asset_id IN (SELECT value FROM json_each(?2))",
    )?;
    let mut rows = stmt.query(params![SIGLIP2_MODEL_NAME, ids_json])?;
    while let Some(row) = rows.next()? {
        let blob = row.get_ref(1)?.as_blob()?;
        if blob.len() != expected_bytes {
            continue;
        }
        decode_blob_into(blob, &mut buf);
        let score = dot_product(query_vec, &buf);
        if score >= min_score {
            ranked.push((row.get::<_, String>(0)?, score));
        }
    }
    ranked.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    ranked.truncate(top_k);
    Ok(ranked)
}

pub fn search_vectors(
    conn: &Connection,
    library_id: &str,
    query_vec: &[f32],
    min_score: f32,
    top_k: usize,
) -> Result<Vec<(String, f32)>> {
    Ok(search_vectors_with_stats(conn, library_id, query_vec, min_score, top_k)?.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scalar_dot(a: &[f32], b: &[f32]) -> f32 {
        a.iter().zip(b).map(|(x, y)| x * y).sum()
    }

    fn pseudo_unit_vec(seed: u64, dim: usize) -> Vec<f32> {
        let mut s = seed.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut v = Vec::with_capacity(dim);
        let mut norm_sq = 0.0f32;
        for _ in 0..dim {
            s ^= s << 13;
            s ^= s >> 7;
            s ^= s << 17;
            let val = ((s & 0xFFFF) as f32 / 32768.0) - 1.0;
            norm_sq += val * val;
            v.push(val);
        }
        let inv = if norm_sq > 0.0 { 1.0 / norm_sq.sqrt() } else { 0.0 };
        for x in &mut v {
            *x *= inv;
        }
        v
    }

    fn insert_asset_vec(
        conn: &Connection,
        lib_id: &str,
        aid: &str,
        vault_state: &str,
        is_deleted: i64,
        vec: &[f32],
        updated_at: &str,
    ) {
        conn.execute(
            "INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,imported_at,is_deleted,vault_state,updated_at)
             VALUES(?1,?2,'photo',?3,?4,?5,?6,?4)",
            params![aid, lib_id, format!("{aid}.jpg"), updated_at, is_deleted, vault_state],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO analysis_semantic_vectors(asset_id,library_id,model_name,dim,vector_blob,updated_at)
             VALUES(?1,?2,?3,?4,?5,?6)",
            params![aid, lib_id, SIGLIP2_MODEL_NAME, vec.len() as i64, encode_f32_blob(vec), updated_at],
        )
        .unwrap();
    }

    #[test]
    fn sq8_compression_vdsp_dot_and_topk_recall_on_768d() {
        let dim = 768usize;
        let count = 256usize;
        let mut sq8 = Sq8Matrix::new(dim, count);
        let mut raw_vecs = Vec::with_capacity(count);
        for i in 0..count {
            let v = pseudo_unit_vec(i as u64 + 1, dim);
            sq8.push_slice(&v);
            raw_vecs.push(v);
        }
        assert_eq!(sq8.len(), count);
        let f32_bytes = count * dim * std::mem::size_of::<f32>();
        let sq8_bytes = sq8.codes.len() + (sq8.min_vals.len() + sq8.scales.len()) * std::mem::size_of::<f32>();
        let ratio = f32_bytes as f64 / sq8_bytes as f64;
        assert!(ratio > 3.9 && ratio < 4.0, "expected ~3.96x memory reduction, got {ratio:.3}");

        let query = pseudo_unit_vec(42, dim);
        let query_sum: f32 = query.iter().copied().sum();
        let mut scratch = vec![0.0f32; dim];

        for v in raw_vecs.iter().take(16) {
            let exact = scalar_dot(&query, v);
            let fast = dot_product(&query, v);
            assert!((exact - fast).abs() < 1e-5, "exact={exact} fast={fast}");
        }

        let mut exact_scores: Vec<(usize, f32)> =
            raw_vecs.iter().enumerate().map(|(i, v)| (i, scalar_dot(&query, v))).collect();
        let mut sq8_scores: Vec<(usize, f32)> = (0..count)
            .map(|i| (i, sq8.dot_row(i, &query, query_sum, &mut scratch)))
            .collect();
        let max_err = exact_scores
            .iter()
            .zip(&sq8_scores)
            .map(|(e, q)| (e.1 - q.1).abs())
            .fold(0.0f32, f32::max);
        assert!(max_err < 0.005, "SQ8 max abs error too large: {max_err}");

        exact_scores.sort_by(|a, b| b.1.total_cmp(&a.1));
        sq8_scores.sort_by(|a, b| b.1.total_cmp(&a.1));
        let exact_top10: std::collections::HashSet<usize> = exact_scores.iter().take(10).map(|x| x.0).collect();
        let sq8_top10: std::collections::HashSet<usize> = sq8_scores.iter().take(10).map(|x| x.0).collect();
        assert_eq!(exact_top10.intersection(&sq8_top10).count(), 10, "Top-10 recall should be 100%");
    }

    #[test]
    fn sq8_handles_empty_zero_norm_and_constant_vectors() {
        assert_eq!(dot_product(&[], &[]), 0.0);
        assert_eq!(dot_product(&[1.0, 2.0], &[1.0]), 0.0);

        let dim = 32usize;
        let mut sq8 = Sq8Matrix::new(dim, 3);
        let zero = vec![0.0f32; dim];
        let constant = vec![0.25f32; dim];
        let unit = pseudo_unit_vec(9, dim);
        sq8.push_slice(&zero);
        sq8.push_slice(&constant);
        sq8.push_slice(&unit);

        let mut scratch = vec![0.0f32; dim];
        let q_sum: f32 = unit.iter().copied().sum();
        assert_eq!(sq8.dot_row(0, &unit, q_sum, &mut scratch), 0.0);
        assert!((sq8.dot_row(1, &unit, q_sum, &mut scratch) - scalar_dot(&constant, &unit)).abs() < 1e-5);
        assert_eq!(sq8.dot_row(2, &zero, 0.0, &mut scratch), 0.0);
    }

    #[test]
    fn two_stage_search_reranks_exact_f32_order() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("vec.sqlite");
        let db = crate::db::Database::open(&db_path).unwrap();
        db.insert_library("lib-1", "test").unwrap();
        let now = crate::db::Database::now();
        let dim = 64usize;
        let query = pseudo_unit_vec(7, dim);
        let mut near_a = query.clone();
        near_a[0] += 0.001;
        let mut near_b = query.clone();
        near_b[0] += 0.002;
        insert_asset_vec(&db.conn, "lib-1", "a", "none", 0, &near_a, &now);
        insert_asset_vec(&db.conn, "lib-1", "b", "none", 0, &near_b, &now);
        let hits = search_vectors(&db.conn, "lib-1", &query, 0.5, 2).unwrap();
        assert_eq!(hits.len(), 2);
        let exp_a = scalar_dot(&query, &near_a);
        let exp_b = scalar_dot(&query, &near_b);
        let (first_id, first_score) = if exp_a >= exp_b { ("a", exp_a) } else { ("b", exp_b) };
        assert_eq!(hits[0].0, first_id);
        assert!((hits[0].1 - first_score).abs() < 1e-5);
    }

    #[test]
    fn incremental_append_handles_background_indexing_and_vault_eviction() {
        let dir = tempfile::tempdir().unwrap();
        let db_path = dir.path().join("inc.sqlite");
        let db = crate::db::Database::open(&db_path).unwrap();
        db.insert_library("lib-inc", "test").unwrap();
        let dim = 32usize;
        let query = pseudo_unit_vec(11, dim);

        // Two assets already visible, only one has a semantic vector so far.
        insert_asset_vec(&db.conn, "lib-inc", "p1", "none", 0, &query, "2026-01-01T00:00:01Z");
        db.conn.execute(
            "INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,imported_at,vault_state,updated_at)
             VALUES('p2','lib-inc','photo','p2.jpg','2026-01-01T00:00:01Z','none','2026-01-01T00:00:01Z')",
            [],
        ).unwrap();

        let entry1 = get_or_load_cached(&db.conn, "lib-inc", dim).unwrap().unwrap();
        assert_eq!(entry1.asset_ids, vec!["p1".to_string()]);

        // Background indexing writes vector for already-visible p2 (delta_vis == 0, delta_vec == 1).
        db.conn.execute(
            "INSERT INTO analysis_semantic_vectors(asset_id,library_id,model_name,dim,vector_blob,updated_at)
             VALUES('p2','lib-inc',?1,?2,?3,'2026-01-01T00:00:05Z')",
            params![SIGLIP2_MODEL_NAME, dim as i64, encode_f32_blob(&query)],
        ).unwrap();

        let entry2 = get_or_load_cached(&db.conn, "lib-inc", dim).unwrap().unwrap();
        assert_eq!(entry2.asset_ids.len(), 2, "incremental append should pick up background vector when delta_vis == 0");
        assert!(entry2.asset_ids.contains(&"p2".to_string()));

        // Moving p1 to vault changes hidden_cnt and delta_vis < 0 -> must reload and drop p1 from cache.
        db.conn.execute(
            "UPDATE logical_assets SET vault_state = 'encrypted_vault' WHERE asset_id = 'p1'",
            [],
        ).unwrap();
        let entry3 = get_or_load_cached(&db.conn, "lib-inc", dim).unwrap().unwrap();
        assert_eq!(entry3.asset_ids, vec!["p2".to_string()]);

        // Soft-deleting p2 must also drop it from cache.
        db.conn.execute(
            "UPDATE logical_assets SET is_deleted = 1 WHERE asset_id = 'p2'",
            [],
        ).unwrap();
        let entry4 = get_or_load_cached(&db.conn, "lib-inc", dim).unwrap().unwrap();
        assert!(entry4.asset_ids.is_empty());
    }

    #[test]
    fn multithreaded_scan_matches_exact_topk_and_evict_idle_works() {
        let dim = 32usize;
        let n = 5000usize;
        let mut ids = Vec::with_capacity(n);
        let mut sq8 = Sq8Matrix::new(dim, n);
        let query = pseudo_unit_vec(99, dim);
        let query_sum: f32 = query.iter().copied().sum();
        let mut scratch = vec![0.0f32; dim];

        for i in 0..n {
            let mut v = pseudo_unit_vec(i as u64 + 1000, dim);
            if i == 123 || i == 4321 {
                v = query.clone();
            }
            ids.push(format!("a-{i:04}"));
            sq8.push_slice(&v);
        }

        let (top_ids, mean, std_dev) = scan_sq8_matrix(&ids, &sq8, &query, 0.2, 5);
        assert!(top_ids.contains(&"a-0123".to_string()));
        assert!(top_ids.contains(&"a-4321".to_string()));
        assert!(mean.is_finite() && std_dev > 0.0);

        let mut single_scores: Vec<(f32, usize)> = (0..n)
            .map(|i| (sq8.dot_row(i, &query, query_sum, &mut scratch), i))
            .collect();
        single_scores.sort_by(|a, b| b.0.total_cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
        let expected_top5: Vec<String> = single_scores.iter().take(5).map(|(_, i)| ids[*i].clone()).collect();
        assert_eq!(&top_ids[..5], &expected_top5[..]);

        // Idle eviction test with a real file-backed cache entry.
        let dir = tempfile::tempdir().unwrap();
        let db = crate::db::Database::open(&dir.path().join("evict.sqlite")).unwrap();
        db.insert_library("lib-ev", "evict").unwrap();
        insert_asset_vec(&db.conn, "lib-ev", "x1", "none", 0, &query, "2026-01-01T00:00:01Z");
        let _ = get_or_load_cached(&db.conn, "lib-ev", dim).unwrap().unwrap();
        assert_eq!(evict_idle_vector_caches(Duration::from_secs(3600)), 0);
        std::thread::sleep(Duration::from_millis(15));
        assert!(evict_idle_vector_caches(Duration::from_millis(5)) >= 1);
    }
}
