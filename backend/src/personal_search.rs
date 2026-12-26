use crate::tag_lexicon::AutoTagHit;
use anyhow::Result;
use rusqlite::{params, Connection, Transaction};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

pub const PROTOTYPE_MODEL: &str = "siglip2_base_p16_224_int8";
const DEFAULT_THRESHOLD: f32 = 0.62;
const NEG_PENALTY_WEIGHT: f32 = 0.35;

/// 用库内所有已学会的个人原型给单条资产的 768 维向量打分，输出命中的个人概念标签。
pub fn score_personal_concepts(
    conn: &Connection,
    library_id: &str,
    embedding: &[f32],
) -> Result<Vec<AutoTagHit>> {
    let mut stmt = conn.prepare(
        "SELECT tag, pos_centroid_blob, neg_centroid_blob, threshold
         FROM analysis_personal_concepts
         WHERE library_id = ?1 AND model_name = ?2 AND pos_centroid_blob IS NOT NULL",
    )?;
    let mut hits = Vec::new();
    let mut rows = stmt.query(params![library_id, PROTOTYPE_MODEL])?;
    while let Some(row) = rows.next()? {
        let tag: String = row.get(0)?;
        let pos = decode_vec(&row.get::<_, Vec<u8>>(1)?);
        let neg = row.get::<_, Option<Vec<u8>>>(2)?.map(|b| decode_vec(&b));
        let threshold = row.get::<_, f64>(3)? as f32;
        let score = prototype_score(embedding, &pos, neg.as_deref());
        if score >= threshold {
            hits.push(AutoTagHit {
                tag,
                category: "personal".to_string(),
                score,
                source: "personal_prototype",
            });
        }
    }
    hits.sort_by(|a, b| b.score.total_cmp(&a.score));
    hits.truncate(3);
    Ok(hits)
}

/// 共享的显式用户正/负标签查询（供 `personal_search` 与 `search_hybrid` 复用，避免重复 SQL 逻辑）。
pub(crate) fn query_explicit_user_tags(
    conn: &Connection,
    library_id: &str,
    query: &str,
) -> Result<(HashSet<String>, HashSet<String>)> {
    let q = query.trim().to_lowercase();
    let mut positive_ids = HashSet::new();
    let mut rejected_ids = HashSet::new();
    if q.is_empty() {
        return Ok((positive_ids, rejected_ids));
    }
    let mut ustmt = conn.prepare_cached(&format!(
        "SELECT u.asset_id, u.tag, u.polarity
         FROM analysis_user_tags u
         JOIN logical_assets a ON a.asset_id = u.asset_id
         WHERE u.tag != '__note__'
           AND (lower(u.tag) = ?2 OR instr(?2, lower(u.tag)) > 0 OR instr(lower(u.tag), ?2) > 0)
           AND a.is_deleted = 0 AND a.vault_state = 'none'
           AND {}",
        crate::query_ops::LIBRARY_SCOPE
    ))?;
    let mut urows = ustmt.query(params![library_id, q])?;
    let q_len = q.chars().count();
    while let Some(row) = urows.next()? {
        let aid: String = row.get(0)?;
        let tag_low = row.get::<_, String>(1)?.to_lowercase();
        let pol: i64 = row.get(2)?;
        let tag_len = tag_low.chars().count();
        let matched = tag_low == q
            || (tag_len == 1 && !tag_low.is_ascii() && q.contains(&tag_low))
            || (tag_len >= 2 && q.contains(&tag_low))
            || (q_len >= 2 && tag_low.contains(&q));
        if matched {
            if pol > 0 {
                positive_ids.insert(aid);
            } else if pol < 0 {
                rejected_ids.insert(aid);
            }
        }
    }
    Ok((positive_ids, rejected_ids))
}

/// 检索期个人模型增强：个人原型视觉召回 + 显式正标签强加权 + 否决样本剔除。
pub fn search_personal_feedback(
    conn: &Connection,
    library_id: &str,
    query: &str,
    top_k: usize,
) -> Result<(Vec<(String, f32)>, HashSet<String>, HashSet<String>)> {
    let (positive_ids, rejected_ids) = query_explicit_user_tags(conn, library_id, query)?;
    if query.trim().is_empty() {
        return Ok((Vec::new(), positive_ids, rejected_ids));
    }
    let ranked = search_personal_concepts_with_rejections(conn, library_id, query, &rejected_ids, top_k)?;
    Ok((ranked, positive_ids, rejected_ids))
}

/// 个人原型纯视觉检索（复用已加载的显式否决集与进程内 SigLIP2 SQ8 紧致矩阵 + vDSP，避免反量化与重复读库）。
pub fn search_personal_concepts_with_rejections(
    conn: &Connection,
    library_id: &str,
    query: &str,
    rejected_ids: &HashSet<String>,
    top_k: usize,
) -> Result<Vec<(String, f32)>> {
    let q = query.trim().to_lowercase();
    if q.is_empty() || top_k == 0 {
        return Ok(Vec::new());
    }
    let terms: Vec<&str> = q.split_whitespace().collect();
    let q_len = q.chars().count();

    let mut matched_concepts: Vec<(Vec<f32>, Option<Vec<f32>>, f32)> = Vec::new();
    let mut cstmt = conn.prepare_cached(
        "SELECT tag, pos_centroid_blob, neg_centroid_blob, threshold
         FROM analysis_personal_concepts
         WHERE library_id = ?1 AND model_name = ?2 AND pos_centroid_blob IS NOT NULL",
    )?;
    let mut crows = cstmt.query(params![library_id, PROTOTYPE_MODEL])?;
    while let Some(row) = crows.next()? {
        let tag: String = row.get(0)?;
        let tag_low = tag.to_lowercase();
        let tag_len = tag_low.chars().count();
        let matches = tag_low == q
            || (tag_len == 1 && !tag_low.is_ascii() && q.contains(&tag_low))
            || (tag_len >= 2 && q.contains(&tag_low))
            || (q_len >= 2 && tag_low.contains(&q))
            || terms.iter().any(|t| {
                let tl = t.chars().count();
                tag_low == *t || (tl >= 2 && tag_low.contains(t))
            });
        if matches {
            let pos = decode_vec(&row.get::<_, Vec<u8>>(1)?);
            let neg = row.get::<_, Option<Vec<u8>>>(2)?.map(|b| decode_vec(&b));
            let thr = row.get::<_, f64>(3)? as f32;
            matched_concepts.push((pos, neg, thr));
        }
    }
    let Some(dim) = matched_concepts.first().map(|c| c.0.len()).filter(|&d| d > 0) else {
        return Ok(Vec::new());
    };

    let mut query_slices: Vec<&[f32]> = Vec::with_capacity(matched_concepts.len() * 2);
    let mut concept_indices: Vec<(usize, Option<usize>, f32)> = Vec::with_capacity(matched_concepts.len());
    for (pos, neg, thr) in &matched_concepts {
        if pos.len() != dim {
            continue;
        }
        let pos_idx = query_slices.len();
        query_slices.push(pos.as_slice());
        let neg_idx = neg.as_deref().filter(|n| n.len() == dim).map(|n| {
            let idx = query_slices.len();
            query_slices.push(n);
            idx
        });
        concept_indices.push((pos_idx, neg_idx, *thr));
    }
    if query_slices.is_empty() {
        return Ok(Vec::new());
    }

    let mut best_scores: HashMap<String, f32> = HashMap::new();
    crate::siglip2_vectors::scan_library_sq8_multi_dots(conn, library_id, &query_slices, |aid, scores| {
        if rejected_ids.contains(aid) {
            return;
        }
        for &(pos_i, neg_i, thr) in &concept_indices {
            let p = scores[pos_i];
            let n = neg_i.map(|ni| scores[ni].max(0.0)).unwrap_or(0.0);
            let s = p - NEG_PENALTY_WEIGHT * n;
            if s >= thr {
                let entry = best_scores.entry(aid.to_string()).or_insert(0.0);
                if s > *entry {
                    *entry = s;
                }
            }
        }
    })?;
    let mut ranked: Vec<(String, f32)> = best_scores.into_iter().collect();
    ranked.sort_by(|a, b| b.1.total_cmp(&a.1));
    ranked.truncate(top_k);
    Ok(ranked)
}

pub fn suggest_untagged_matches(
    tx: &Transaction<'_>,
    library_id: &str,
    pos_centroid: &[f32],
    neg_centroid: Option<&[f32]>,
    threshold: f32,
    exclude: &HashSet<String>,
    limit: usize,
) -> Result<Vec<Value>> {
    if pos_centroid.is_empty() || limit == 0 {
        return Ok(Vec::new());
    }
    let mut queries = vec![pos_centroid];
    if let Some(neg) = neg_centroid.filter(|n| n.len() == pos_centroid.len()) {
        queries.push(neg);
    }
    let mut scored: Vec<(String, f32)> = Vec::new();
    crate::siglip2_vectors::scan_library_sq8_multi_dots(tx, library_id, &queries, |aid, scores| {
        if exclude.contains(aid) {
            return;
        }
        let p = scores[0];
        let n = scores.get(1).copied().unwrap_or(0.0).max(0.0);
        let s = p - NEG_PENALTY_WEIGHT * n;
        if s >= threshold {
            scored.push((aid.to_string(), s));
        }
    })?;
    scored.sort_by(|a, b| b.1.total_cmp(&a.1));
    scored.truncate(limit);
    let mut stmt = tx.prepare_cached("SELECT primary_filename FROM logical_assets WHERE asset_id = ?1")?;
    let mut out = Vec::with_capacity(scored.len());
    for (aid, s) in scored {
        let fname: String = stmt.query_row([&aid], |r| r.get(0)).unwrap_or_default();
        out.push(json!({
            "asset_id": aid,
            "primary_filename": fname,
            "similarity": (s * 1000.0).round() / 1000.0
        }));
    }
    Ok(out)
}

pub fn prototype_score(vec: &[f32], pos: &[f32], neg: Option<&[f32]>) -> f32 {
    let p = dot_vec(vec, pos);
    let n = neg.map(|nv| dot_vec(vec, nv).max(0.0)).unwrap_or(0.0);
    p - NEG_PENALTY_WEIGHT * n
}

pub fn compute_adaptive_threshold(pos_vecs: &[Vec<f32>], centroid: Option<&[f32]>) -> f32 {
    let Some(c) = centroid else {
        return DEFAULT_THRESHOLD;
    };
    if pos_vecs.len() < 2 {
        return DEFAULT_THRESHOLD;
    }
    let min_sim = pos_vecs.iter().map(|v| dot_vec(v, c)).fold(f32::INFINITY, f32::min);
    (min_sim - 0.08).clamp(0.52, 0.70)
}

pub fn mean_normalize(vecs: &[Vec<f32>]) -> Option<Vec<f32>> {
    let dim = vecs.first()?.len();
    if dim == 0 {
        return None;
    }
    let mut sum = vec![0.0f32; dim];
    let mut count = 0usize;
    for v in vecs {
        if v.len() == dim {
            for (s, &x) in sum.iter_mut().zip(v.iter()) {
                *s += x;
            }
            count += 1;
        }
    }
    if count == 0 {
        return None;
    }
    let norm = sum.iter().map(|x| x * x).sum::<f32>().sqrt();
    if !norm.is_finite() || norm <= f32::EPSILON {
        return None;
    }
    sum.iter_mut().for_each(|x| *x /= norm);
    Some(sum)
}

pub fn encode_vec(vec: &[f32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(vec.len() * 4);
    for &v in vec {
        out.extend_from_slice(&v.to_le_bytes());
    }
    out
}

pub fn decode_vec(blob: &[u8]) -> Vec<f32> {
    blob.chunks_exact(4)
        .map(|c| f32::from_le_bytes([c[0], c[1], c[2], c[3]]))
        .collect()
}

pub fn dot_vec(a: &[f32], b: &[f32]) -> f32 {
    if a.len() != b.len() {
        return 0.0;
    }
    a.iter().zip(b.iter()).map(|(x, y)| x * y).sum()
}
