//! Storage operations on existing embeddings do not require an inference runtime.
use anyhow::Result;
use rusqlite::{params, Connection};
use std::{cmp::Ordering, collections::BinaryHeap};

pub const SIGLIP2_MODEL_NAME: &str = "siglip2_base_p16_224_int8";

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

pub fn dot_product(a: &[f32], b: &[f32]) -> f32 {
    if a.len() != b.len() {
        return 0.0;
    }
    a.iter().zip(b.iter()).map(|(x, y)| x * y).sum()
}

/// Four independent lanes let LLVM emit unaligned SIMD loads without casting
/// SQLite's byte slice to an aligned f32 slice. Keep the original reduction
/// order: rounding can affect candidates right at the similarity threshold.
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

// A max-heap with the worst retained match at the root. Prefer earlier rows
// on equal scores; IDs only need to be copied for entries that make the cut.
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

/// 在库内（含已合并附挂库）零拷贝扫描二进制向量表，返回按余弦相似度降序的候选 (asset_id, score)。
pub fn search_vectors(
    conn: &Connection,
    library_id: &str,
    query_vec: &[f32],
    min_score: f32,
    top_k: usize,
) -> Result<Vec<(String, f32)>> {
    if top_k == 0 {
        return Ok(Vec::new());
    }
    // Resolve the visible origins once, not via an EXISTS correlated with
    // each asset. Visibility stays anchored on logical_assets (not v.library_id).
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

    let mut best: BinaryHeap<Candidate> = BinaryHeap::with_capacity(top_k.min(256));
    let mut rows = stmt.query(params![SIGLIP2_MODEL_NAME, library_id])?;
    let mut position = 0;
    while let Some(row) = rows.next()? {
        let score = dot_product_le_bytes(query_vec, row.get_ref(1)?.as_blob()?);
        if score >= min_score {
            position += 1;
            if best.len() < top_k {
                best.push(Candidate {
                    score,
                    position,
                    asset_id: row.get(0)?,
                });
            } else if let Some(mut worst) = best.peek_mut() {
                if score.total_cmp(&worst.score).is_gt() {
                    let id = row.get_ref(0)?.as_str()?;
                    worst.asset_id.clear();
                    worst.asset_id.push_str(id);
                    worst.score = score;
                    worst.position = position;
                }
            }
        }
    }

    Ok(best
        .into_sorted_vec()
        .into_iter()
        .map(|item| (item.asset_id, item.score))
        .collect())
}
