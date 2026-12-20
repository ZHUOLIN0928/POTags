//! Storage operations on existing embeddings + in-memory contiguous vector cache for sub-5ms search.
use anyhow::Result;
use rusqlite::{params, Connection};
use std::{
    cmp::Ordering,
    collections::{BinaryHeap, HashMap},
    sync::{
        atomic::{AtomicU64, Ordering as AtomicOrdering},
        Arc, Mutex, OnceLock,
    },
};

pub const SIGLIP2_MODEL_NAME: &str = "siglip2_base_p16_224_int8";
static LRU_TICK: AtomicU64 = AtomicU64::new(1);

struct CachedLibraryVectors {
    fingerprint: (i64, String, i64),
    dim: usize,
    last_used: AtomicU64,
    asset_ids: Vec<String>,
    id_to_idx: HashMap<String, usize>,
    matrix: Vec<f32>,
}

static VECTOR_CACHE: OnceLock<Mutex<HashMap<String, Arc<CachedLibraryVectors>>>> = OnceLock::new();

pub fn clear_vector_cache() {
    if let Some(cache) = VECTOR_CACHE.get() {
        cache.lock().unwrap_or_else(|e| e.into_inner()).clear();
    }
    crate::video_segment_vectors::clear_video_segment_cache();
}

pub fn encode_f32_blob(vec: &[f32]) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(vec.len() * 4);
    for &v in vec {
        bytes.extend_from_slice(&v.to_le_bytes());
    }
    bytes
}

pub fn decode_f32_blob(blob: &[u8]) -> Vec<f32> {
    blob.chunks_exact(4)
        .map(|chunk| f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]))
        .collect()
}

#[inline]
pub fn dot_product(a: &[f32], b: &[f32]) -> f32 {
    if a.len() != b.len() {
        return 0.0;
    }
    let (a4, a_tail) = a.as_chunks::<4>();
    let (b4, b_tail) = b.as_chunks::<4>();
    let mut sums = [0.0f32; 4];
    for (x, y) in a4.iter().zip(b4) {
        sums[0] += x[0] * y[0];
        sums[1] += x[1] * y[1];
        sums[2] += x[2] * y[2];
        sums[3] += x[3] * y[3];
    }
    let mut total = (sums[0] + sums[1]) + (sums[2] + sums[3]);
    for (x, y) in a_tail.iter().zip(b_tail) {
        total += x * y;
    }
    total
}

#[inline]
pub fn dot_product_le_bytes(query: &[f32], blob: &[u8]) -> f32 {
    if blob.len() != std::mem::size_of_val(query) {
        return 0.0;
    }
    let (queries, query_tail) = query.as_chunks::<4>();
    let (blocks, byte_tail) = blob.as_chunks::<16>();
    let mut sums = [0.0f32; 4];
    for (q, block) in queries.iter().zip(blocks) {
        let (lanes, _) = block.as_chunks::<4>();
        for i in 0..4 {
            sums[i] += q[i] * f32::from_le_bytes(lanes[i]);
        }
    }
    let mut sum = (sums[0] + sums[1]) + (sums[2] + sums[3]);
    for (q, bytes) in query_tail.iter().zip(byte_tail.as_chunks::<4>().0) {
        sum += q * f32::from_le_bytes(*bytes);
    }
    sum
}

struct Candidate {
    score: f32,
    position: usize,
    asset_id: String,
}

impl Ord for Candidate {
    fn cmp(&self, other: &Self) -> Ordering {
        other
            .score
            .total_cmp(&self.score)
            .then(self.position.cmp(&other.position))
    }
}

impl PartialOrd for Candidate {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl PartialEq for Candidate {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other).is_eq()
    }
}

impl Eq for Candidate {}

pub fn invalidate_vector_cache() {
    clear_vector_cache();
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
        "SELECT COUNT(*), COALESCE(MAX(v.updated_at), '')
         FROM analysis_semantic_vectors v
         WHERE v.model_name = ?1
           AND v.library_id IN (
               SELECT ?2
               UNION ALL
               SELECT l.library_id FROM libraries l
               WHERE l.merge_state = 'merged_attached'
                 AND EXISTS (SELECT 1 FROM libraries p WHERE p.library_id = ?2 AND p.is_primary = 1)
           )",
        params![SIGLIP2_MODEL_NAME, library_id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let visible_cnt: i64 = conn.query_row(
        "SELECT COUNT(*) FROM logical_assets a
         WHERE a.is_deleted = 0 AND a.vault_state = 'none'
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
    Ok((cnt, max_ts, visible_cnt))
}

fn load_library_matrix(
    conn: &Connection,
    library_id: &str,
    expected_dim: usize,
    est_rows: usize,
) -> Result<(Vec<String>, Vec<f32>)> {
    let mut stmt = conn.prepare_cached(
        "SELECT v.asset_id, v.vector_blob
         FROM analysis_semantic_vectors v
         JOIN logical_assets a ON a.asset_id = v.asset_id
         WHERE v.model_name = ?1
           AND a.is_deleted = 0
           AND a.vault_state = 'none'
           AND a.origin_library_id IN (
               SELECT ?2
               UNION ALL
               SELECT l.library_id FROM libraries l
               WHERE l.merge_state = 'merged_attached'
                 AND EXISTS (SELECT 1 FROM libraries p WHERE p.library_id = ?2 AND p.is_primary = 1)
           )",
    )?;
    let mut ids = Vec::with_capacity(est_rows);
    let mut matrix = Vec::with_capacity(est_rows.saturating_mul(expected_dim));
    let expected_bytes = expected_dim * 4;
    let mut rows = stmt.query(params![SIGLIP2_MODEL_NAME, library_id])?;
    while let Some(row) = rows.next()? {
        let blob = row.get_ref(1)?.as_blob()?;
        if blob.len() != expected_bytes {
            continue;
        }
        ids.push(row.get::<_, String>(0)?);
        for chunk in blob.chunks_exact(4) {
            matrix.push(f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
        }
    }
    Ok((ids, matrix))
}

fn get_or_load_cached(
    conn: &Connection,
    library_id: &str,
    dim: usize,
) -> Result<Option<Arc<CachedLibraryVectors>>> {
    let Some(cache_key) = db_cache_key(conn, library_id) else {
        return Ok(None);
    };
    let fp = current_fingerprint(conn, library_id)?;
    let cache = VECTOR_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let prev = {
        let guard = cache.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hit) = guard
            .get(&cache_key)
            .filter(|c| c.fingerprint == fp && c.dim == dim)
        {
            hit.last_used.store(LRU_TICK.fetch_add(1, AtomicOrdering::Relaxed), AtomicOrdering::Relaxed);
            return Ok(Some(Arc::clone(hit)));
        }
        guard.get(&cache_key).cloned()
    };

    // 增量追加路径：仅当可见资产与向量增量一致且无删除/移入保险箱时增量拉取；否则全量重载避免隐私陈旧。
    let mut incremental_entry: Option<CachedLibraryVectors> = None;
    if let Some(ref old) = prev {
        let delta_vec = fp.0 - old.fingerprint.0;
        let delta_vis = fp.2 - old.fingerprint.2;
        if old.dim == dim
            && delta_vec >= 0
            && delta_vis >= 0
            && delta_vis == delta_vec
            && !old.fingerprint.1.is_empty()
            && fp.1 >= old.fingerprint.1
            && (delta_vec as usize) <= (old.asset_ids.len() / 4).max(64)
        {
            let mut asset_ids = old.asset_ids.clone();
            let mut id_to_idx = old.id_to_idx.clone();
            let mut matrix = old.matrix.clone();
            let expected_bytes = dim * 4;
            let mut stmt = conn.prepare_cached(
                "SELECT v.asset_id, v.vector_blob
                 FROM analysis_semantic_vectors v
                 JOIN logical_assets a ON a.asset_id = v.asset_id
                 WHERE v.model_name = ?1
                   AND v.updated_at >= ?3
                   AND a.is_deleted = 0
                   AND a.vault_state = 'none'
                   AND a.origin_library_id IN (
                       SELECT ?2
                       UNION ALL
                       SELECT l.library_id FROM libraries l
                       WHERE l.merge_state = 'merged_attached'
                         AND EXISTS (SELECT 1 FROM libraries p WHERE p.library_id = ?2 AND p.is_primary = 1)
                   )",
            )?;
            let mut rows = stmt.query(params![SIGLIP2_MODEL_NAME, library_id, old.fingerprint.1])?;
            while let Some(row) = rows.next()? {
                let blob = row.get_ref(1)?.as_blob()?;
                if blob.len() != expected_bytes {
                    continue;
                }
                let aid: String = row.get(0)?;
                if let Some(&idx) = id_to_idx.get(&aid) {
                    let start = idx * dim;
                    for (j, chunk) in blob.chunks_exact(4).enumerate() {
                        matrix[start + j] = f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
                    }
                } else {
                    let idx = asset_ids.len();
                    id_to_idx.insert(aid.clone(), idx);
                    asset_ids.push(aid);
                    for chunk in blob.chunks_exact(4) {
                        matrix.push(f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
                    }
                }
            }
            if asset_ids.len() as i64 <= fp.0 {
                incremental_entry = Some(CachedLibraryVectors {
                    fingerprint: fp.clone(),
                    dim,
                    last_used: AtomicU64::new(LRU_TICK.fetch_add(1, AtomicOrdering::Relaxed)),
                    asset_ids,
                    id_to_idx,
                    matrix,
                });
            }
        }
    }

    let entry = Arc::new(match incremental_entry {
        Some(inc) => inc,
        None => {
            let (asset_ids, matrix) = load_library_matrix(conn, library_id, dim, fp.0.max(0) as usize)?;
            let id_to_idx = asset_ids
                .iter()
                .enumerate()
                .map(|(i, id)| (id.clone(), i))
                .collect();
            CachedLibraryVectors {
                fingerprint: fp,
                dim,
                last_used: AtomicU64::new(LRU_TICK.fetch_add(1, AtomicOrdering::Relaxed)),
                asset_ids,
                id_to_idx,
                matrix,
            }
        }
    });
    let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
    if guard.len() >= 4 && !guard.contains_key(&cache_key) {
        if let Some(oldest_key) = guard
            .iter()
            .min_by_key(|(_, v)| v.last_used.load(AtomicOrdering::Relaxed))
            .map(|(k, _)| k.clone())
        {
            guard.remove(&oldest_key);
        }
    }
    guard.insert(cache_key, Arc::clone(&entry));
    Ok(Some(entry))
}

/// 共享给个人原型等模块零拷贝无锁扫描进程内向量矩阵，避免重复读 SQLite BLOB 与堆分配。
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
    if let Some(entry) = get_or_load_cached(conn, library_id, dim)? {
        for (aid, vec) in entry.asset_ids.iter().zip(entry.matrix.chunks_exact(dim)) {
            visitor(aid, vec);
        }
        return Ok(());
    }
    let (asset_ids, matrix) = load_library_matrix(conn, library_id, dim, 64)?;
    for (aid, vec) in asset_ids.iter().zip(matrix.chunks_exact(dim)) {
        visitor(aid, vec);
    }
    Ok(())
}

/// 进程内紧致矩阵向量检索（附带分布均值与标准差，供自适应噪声门控使用）。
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

    // 锁内仅克隆 Arc，实际 SIMD 扫描完全无锁并发执行；并叠加视频分段 Max-Pool 挽救长视频短时高光片段
    let (ranked, mean, std_dev) = if let Some(entry) = get_or_load_cached(conn, library_id, dim)? {
        scan_contiguous_matrix(
            &entry.asset_ids,
            &entry.matrix,
            dim,
            query_vec,
            min_score,
            top_k,
        )
    } else {
        let (asset_ids, matrix) = load_library_matrix(conn, library_id, dim, 64)?;
        scan_contiguous_matrix(
            &asset_ids,
            &matrix,
            dim,
            query_vec,
            min_score,
            top_k,
        )
    };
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

fn scan_contiguous_matrix(
    asset_ids: &[String],
    matrix: &[f32],
    dim: usize,
    query_vec: &[f32],
    min_score: f32,
    top_k: usize,
) -> (Vec<(String, f32)>, f32, f32) {
    let n = asset_ids.len();
    if n == 0 {
        return (Vec::new(), 0.0, 0.0);
    }
    let mut best: BinaryHeap<Candidate> = BinaryHeap::with_capacity(top_k.min(256));
    let mut sum = 0.0f64;
    let mut sum_sq = 0.0f64;
    for (idx, chunk) in matrix.chunks_exact(dim).enumerate() {
        let score = dot_product(query_vec, chunk);
        sum += score as f64;
        sum_sq += (score as f64) * (score as f64);
        if score >= min_score {
            if best.len() < top_k {
                best.push(Candidate {
                    score,
                    position: idx + 1,
                    asset_id: asset_ids[idx].clone(),
                });
            } else if let Some(mut worst) = best.peek_mut() {
                if score.total_cmp(&worst.score).is_gt() {
                    worst.asset_id.clear();
                    worst.asset_id.push_str(&asset_ids[idx]);
                    worst.score = score;
                    worst.position = idx + 1;
                }
            }
        }
    }
    let mean = (sum / n as f64) as f32;
    let var = (sum_sq / n as f64 - (sum / n as f64).powi(2)).max(0.0);
    let std_dev = var.sqrt() as f32;
    let ranked = best
        .into_sorted_vec()
        .into_iter()
        .map(|item| (item.asset_id, item.score))
        .collect();
    (ranked, mean, std_dev)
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
