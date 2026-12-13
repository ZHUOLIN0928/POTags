use crate::{
    engine::asset_json_from_row,
    models::SearchFilters,
    query_ops::{push_clause, push_param, ASSET_COLS, ASSET_JOIN, LIBRARY_SCOPE, NORMALIZED_TS_SQL, OCR_SQL},
};
use anyhow::Result;
use rusqlite::{params_from_iter, types::Value as SqlValue, Connection};
use serde_json::Value;
use std::collections::HashMap;

const RRF_K: f32 = 60.0;
const FUZZY_MIN_SCORE: f64 = 0.78;
const SEMANTIC_MIN_SCORE: f32 = 0.08;

/// 多路混合检索：FTS5 精确/跨列多词 + `strsim` 模糊容错 + SigLIP2 开放语义向量 RRF 融合。
pub fn hybrid_search(
    conn: &Connection,
    library_id: &str,
    query: &str,
    fts_expr: Option<&str>,
    filters: &SearchFilters,
    limit: i64,
) -> Result<(Vec<Value>, i64)> {
    let trimmed = query.trim();
    let max_candidates = (limit.clamp(1, 500) as usize * 3).max(60);

    let mut rrf_scores: HashMap<String, f32> = HashMap::new();

    // 1. 通道 A：FTS5 BM25 排序召回（权重最高）
    if let Some(expr) = fts_expr {
        let fts_ids = fts_rank_ids(conn, library_id, expr, filters, max_candidates)?;
        for (rank, id) in fts_ids.into_iter().enumerate() {
            *rrf_scores.entry(id).or_default() += 2.0 / (RRF_K + rank as f32 + 1.0);
        }
    }

    let mut semantic_qvec: Option<Vec<f32>> = None;
    // 2. 通道 C：SigLIP2 开放语义搜图（优先于重型模糊全扫执行）
    #[cfg(target_os = "macos")]
    if !trimmed.is_empty() && crate::siglip2::text_available() {
        let has_vectors: i64 = conn
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM analysis_semantic_vectors LIMIT 1)",
                [],
                |r| r.get(0),
            )
            .unwrap_or(0);
        if has_vectors == 1 {
            if let Ok(qvec) = crate::siglip2::embed_text(trimmed) {
                if let Ok(sem_hits) =
                    crate::siglip2::search_vectors(conn, library_id, &qvec, SEMANTIC_MIN_SCORE, max_candidates)
                {
                    let allowed = filter_eligible_ids(conn, library_id, filters, &sem_hits)?;
                    for (rank, (id, sim)) in sem_hits.into_iter().enumerate() {
                        if allowed.contains(&id) {
                            let boost = 1.4 + sim.max(0.0);
                            *rrf_scores.entry(id).or_default() += boost / (RRF_K + rank as f32 + 1.0);
                        }
                    }
                }
                semantic_qvec = Some(qvec);
            }
        }
    }

    // 3. 通道 D：个人语义原型与正负反馈回路（用户手动标注优先、相似原型召回、否决样本剔除）
    let mut rejected_after = std::collections::HashSet::new();
    if !trimmed.is_empty() {
        if let Ok((proto_hits, pos_ids, rejected_ids)) =
            crate::personal_concepts::search_personal_feedback(conn, library_id, trimmed, max_candidates)
        {
            if !proto_hits.is_empty() {
                let allowed = filter_eligible_ids(conn, library_id, filters, &proto_hits)?;
                for (rank, (id, sim)) in proto_hits.into_iter().enumerate() {
                    if allowed.contains(&id) {
                        let boost = 2.2 + sim.max(0.0);
                        *rrf_scores.entry(id).or_default() += boost / (RRF_K + rank as f32 + 1.0);
                    }
                }
            }
            if !pos_ids.is_empty() {
                let pos_pairs: Vec<(String, f32)> = pos_ids.into_iter().map(|id| (id, 1.0)).collect();
                let allowed = filter_eligible_ids(conn, library_id, filters, &pos_pairs)?;
                for (id, _) in pos_pairs {
                    if allowed.contains(&id) {
                        *rrf_scores.entry(id).or_default() += 3.0 / (RRF_K + 1.0);
                    }
                }
            }
            rejected_after = rejected_ids;
        }
    }

    // 4. 通道 B：模糊容错兜底（仅当 FTS + 语义 + 个人原型综合命中极少时触发，避免在大库高频搜索中浪费 2000 行 Levenshtein 扫描）
    if !trimmed.is_empty() && rrf_scores.len() < (limit as usize).min(12) {
        let fuzzy_ids = fuzzy_rank_ids(conn, library_id, trimmed, filters, max_candidates)?;
        for (rank, (id, sim)) in fuzzy_ids.into_iter().enumerate() {
            *rrf_scores.entry(id).or_default() += (sim as f32) / (RRF_K + rank as f32 + 1.0);
        }
    }
    for rej in rejected_after {
        rrf_scores.remove(&rej);
    }

    if rrf_scores.is_empty() {
        return Ok((Vec::new(), 0));
    }

    let mut ranked: Vec<(String, f32)> = rrf_scores.into_iter().collect();
    ranked.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    let total_matched = ranked.len() as i64;
    ranked.truncate(limit.clamp(1, 500) as usize);

    let items = hydrate_assets_in_order(conn, &ranked, trimmed, semantic_qvec.as_deref())?;
    Ok((items, total_matched))
}

fn build_filter_clauses(
    library_id: &str,
    filters: &SearchFilters,
) -> (Vec<String>, Vec<SqlValue>) {
    let mut values = vec![SqlValue::Text(library_id.to_string())];
    let mut clauses = vec![
        "a.is_deleted = 0".to_string(),
        "a.vault_state = 'none'".to_string(),
        LIBRARY_SCOPE.to_string(),
    ];
    push_clause(&mut clauses, &mut values, "a.ai_provenance_kind =", filters.ai_provenance_kind.as_deref());
    push_clause(&mut clauses, &mut values, "a.media_kind =", filters.media_kind.as_deref());
    if let Some(has_ocr) = filters.has_ocr {
        clauses.push(if has_ocr { OCR_SQL.to_string() } else { format!("NOT ({OCR_SQL})") });
    }
    let from_expr = format!("({NORMALIZED_TS_SQL}) >=");
    let to_expr = format!("({NORMALIZED_TS_SQL}) <=");
    push_clause(&mut clauses, &mut values, &from_expr, filters.date_from.as_deref());
    let date_to = filters
        .date_to
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| {
            if s.len() == 10 && !s.contains('T') {
                format!("{s}T23:59:59.999999999Z")
            } else {
                s.to_string()
            }
        });
    push_clause(&mut clauses, &mut values, &to_expr, date_to.as_deref());
    (clauses, values)
}

fn fts_rank_ids(
    conn: &Connection,
    library_id: &str,
    fts_expr: &str,
    filters: &SearchFilters,
    max_candidates: usize,
) -> Result<Vec<String>> {
    let (mut clauses, mut values) = build_filter_clauses(library_id, filters);
    let m_ph = push_param(&mut values, SqlValue::Text(fts_expr.to_string()));
    clauses.push(format!("fts_asset_search MATCH {m_ph}"));
    let l_ph = push_param(&mut values, SqlValue::Integer((max_candidates * 2) as i64));
    let sql = format!(
        "SELECT a.asset_id FROM fts_asset_search f
         JOIN logical_assets a ON a.asset_id = f.asset_id
         WHERE {} ORDER BY bm25(fts_asset_search) ASC LIMIT {l_ph}",
        clauses.join(" AND ")
    );
    let mut stmt = conn.prepare(&sql)?;
    let raw_ids = stmt
        .query_map(params_from_iter(values), |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let mut seen = std::collections::HashSet::new();
    let mut unique = Vec::with_capacity(raw_ids.len().min(max_candidates));
    for id in raw_ids {
        if seen.insert(id.clone()) {
            unique.push(id);
            if unique.len() >= max_candidates {
                break;
            }
        }
    }
    Ok(unique)
}

fn fuzzy_rank_ids(
    conn: &Connection,
    library_id: &str,
    query: &str,
    filters: &SearchFilters,
    max_candidates: usize,
) -> Result<Vec<(String, f64)>> {
    let (clauses, values) = build_filter_clauses(library_id, filters);
    let sql = format!(
        "SELECT a.asset_id, a.primary_filename, COALESCE(a.location_label, ''),
                COALESCE((SELECT group_concat(s.text_summary, ' ') FROM asset_signals s
                          WHERE s.asset_id = a.asset_id AND s.text_summary IS NOT NULL), '')
         FROM logical_assets a
         WHERE {} LIMIT 2000",
        clauses.join(" AND ")
    );
    let q_terms: Vec<String> = query
        .split_whitespace()
        .map(|t| t.to_ascii_lowercase())
        .filter(|t| t.chars().count() >= 2)
        .collect();
    if q_terms.is_empty() {
        return Ok(Vec::new());
    }

    let mut stmt = conn.prepare(&sql)?;
    let mut rows = stmt.query(params_from_iter(values))?;
    let mut scored: Vec<(String, f64)> = Vec::new();
    while let Some(row) = rows.next()? {
        let asset_id: String = row.get(0)?;
        let haystack = format!(
            "{} {} {}",
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?
        )
        .to_ascii_lowercase();
        let tokens: Vec<&str> = haystack
            .split(|c: char| !c.is_alphanumeric())
            .filter(|s| s.chars().count() >= 2)
            .collect();
        let mut total_sim = 0.0f64;
        let mut all_ok = true;
        for term in &q_terms {
            let best = best_fuzzy_match(term, &haystack, &tokens);
            if best < FUZZY_MIN_SCORE {
                all_ok = false;
                break;
            }
            total_sim += best;
        }
        if all_ok {
            scored.push((asset_id, total_sim / q_terms.len() as f64));
        }
    }
    scored.sort_by(|a, b| b.1.total_cmp(&a.1));
    scored.truncate(max_candidates);
    Ok(scored)
}

fn best_fuzzy_match(term: &str, haystack: &str, tokens: &[&str]) -> f64 {
    if haystack.contains(term) {
        return 1.0;
    }
    let mut best = 0.0f64;
    for tok in tokens {
        let jw = strsim::jaro_winkler(term, tok);
        if jw > best {
            best = jw;
        }
        // 中文或连续短语窗口滑动容错（允许单字错别字）
        let t_chars: Vec<char> = term.chars().collect();
        let h_chars: Vec<char> = tok.chars().collect();
        if t_chars.len() >= 2 && h_chars.len() > t_chars.len() && h_chars.len() <= 80 {
            let win = t_chars.len();
            for start in 0..=(h_chars.len() - win) {
                let slice: String = h_chars[start..start + win].iter().collect();
                let dist = strsim::levenshtein(term, &slice);
                let sim = 1.0 - (dist as f64 / win as f64);
                if sim > best {
                    best = sim;
                }
            }
        }
    }
    best
}

fn filter_eligible_ids(
    conn: &Connection,
    library_id: &str,
    filters: &SearchFilters,
    candidates: &[(String, f32)],
) -> Result<std::collections::HashSet<String>> {
    if candidates.is_empty() {
        return Ok(std::collections::HashSet::new());
    }
    let (mut clauses, mut values) = build_filter_clauses(library_id, filters);
    let phs: Vec<String> = candidates
        .iter()
        .map(|(id, _)| push_param(&mut values, SqlValue::Text(id.clone())))
        .collect();
    clauses.push(format!("a.asset_id IN ({})", phs.join(",")));
    let sql = format!("SELECT a.asset_id FROM logical_assets a WHERE {}", clauses.join(" AND "));
    let mut stmt = conn.prepare(&sql)?;
    let set = stmt
        .query_map(params_from_iter(values), |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<std::collections::HashSet<_>>>()?;
    Ok(set)
}

fn hydrate_assets_in_order(
    conn: &Connection,
    ranked: &[(String, f32)],
    query: &str,
    query_vec: Option<&[f32]>,
) -> Result<Vec<Value>> {
    if ranked.is_empty() {
        return Ok(Vec::new());
    }
    let mut values: Vec<SqlValue> = Vec::with_capacity(ranked.len());
    let phs: Vec<String> = ranked
        .iter()
        .map(|(id, _)| push_param(&mut values, SqlValue::Text(id.clone())))
        .collect();
    let sql = format!(
        "SELECT {ASSET_COLS} FROM logical_assets a {ASSET_JOIN}
         WHERE a.asset_id IN ({}) GROUP BY a.asset_id",
        phs.join(",")
    );
    let mut stmt = conn.prepare(&sql)?;
    let mut map: HashMap<String, Value> = HashMap::new();
    let mut rows = stmt.query(params_from_iter(values))?;
    while let Some(row) = rows.next()? {
        let mut item = asset_json_from_row(row)?;
        if let Some(id) = item["asset_id"].as_str().map(str::to_string) {
            if item["media_kind"] == "video" {
                if let Some(seg) = crate::speech_asr::resolve_video_matched_segment(conn, &id, query, query_vec) {
                    if let Some(obj) = item.as_object_mut() {
                        obj.insert("matched_segment".into(), seg);
                    }
                }
            }
            map.insert(id, item);
        }
    }
    Ok(ranked.iter().filter_map(|(id, _)| map.remove(id)).collect())
}
