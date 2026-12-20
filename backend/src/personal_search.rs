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

/// 检索期个人模型增强：个人原型视觉召回 + 显式正标签强加权 + 否决样本剔除。
pub fn search_personal_feedback(
    conn: &Connection,
    library_id: &str,
    query: &str,
    top_k: usize,
) -> Result<(Vec<(String, f32)>, HashSet<String>, HashSet<String>)> {
    let q = query.trim().to_lowercase();
    if q.is_empty() {
        return Ok((Vec::new(), HashSet::new(), HashSet::new()));
    }

    let mut positive_ids = HashSet::new();
    let mut rejected_ids = HashSet::new();
    let mut ustmt = conn.prepare(&format!(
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

    let ranked = search_personal_concepts_with_rejections(conn, library_id, query, &rejected_ids, top_k)?;
    Ok((ranked, positive_ids, rejected_ids))
}

/// 个人原型纯视觉检索（复用已加载的显式否决集与进程内 SigLIP2 向量矩阵，避免重复读库和堆分配）。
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

    let mut matched_concepts: Vec<(String, Vec<f32>, Option<Vec<f32>>, f32)> = Vec::new();
    let mut cstmt = conn.prepare(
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
            matched_concepts.push((tag, pos, neg, thr));
        }
    }
    if matched_concepts.is_empty() {
        return Ok(Vec::new());
    }

    let dim = matched_concepts[0].1.len();
    let mut best_scores: HashMap<String, f32> = HashMap::new();
    crate::siglip2_vectors::scan_library_vectors(conn, library_id, dim, |aid, vec| {
        if rejected_ids.contains(aid) {
            return;
        }
        for (_, pos, neg, thr) in &matched_concepts {
            let s = prototype_score(vec, pos, neg.as_deref());
            if s >= *thr {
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
    let mut scored: Vec<(String, f32)> = Vec::new();
    crate::siglip2_vectors::scan_library_vectors(tx, library_id, pos_centroid.len(), |aid, vec| {
        if exclude.contains(aid) {
            return;
        }
        let s = prototype_score(vec, pos_centroid, neg_centroid);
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
