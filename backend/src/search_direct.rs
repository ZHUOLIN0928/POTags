//! 混合检索直查与模糊兜底子模块：
//! - 预匹配命名人物 ID 后走 `analysis_face_observations` 索引驱动，避免非人名查询扫描全库人脸表；
//! - 自然语义长句跳过全表无索引 `LIKE '%...%'` 扫描，仅保留索引人物直查；
//! - 保持 `search_hybrid.rs` 单一职责与行数充裕。
use crate::{
    models::SearchFilters,
    query_ops::{apply_date_bounds, push_clause, push_param, INSTANT_SQL, LIBRARY_SCOPE, OCR_SQL},
    search_ranking::{best_fuzzy_match, QueryIntent},
};
use anyhow::Result;
use rusqlite::{params_from_iter, types::Value as SqlValue, Connection};
use std::collections::{HashMap, HashSet};

const FUZZY_MIN_SCORE: f64 = 0.78;

pub(crate) fn build_filter_clauses(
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
    apply_date_bounds(&mut clauses, &mut values, filters);
    (clauses, values)
}

fn escape_like_pat(raw: &str) -> String {
    format!("%{}%", raw.replace('%', "\\%").replace('_', "\\_"))
}

fn find_matching_identities(conn: &Connection, patterns: &[String]) -> Result<Vec<(String, String)>> {
    if patterns.is_empty() {
        return Ok(Vec::new());
    }
    let mut values: Vec<SqlValue> = Vec::with_capacity(patterns.len());
    let preds: Vec<String> = patterns
        .iter()
        .map(|pat| {
            let ph = push_param(&mut values, SqlValue::Text(pat.clone()));
            format!("lower(display_name) LIKE {ph} ESCAPE '\\'")
        })
        .collect();
    let sql = format!(
        "SELECT identity_id, lower(display_name) FROM analysis_face_identities
         WHERE display_name IS NOT NULL AND ({})
         LIMIT 64",
        preds.join(" OR ")
    );
    let mut stmt = conn.prepare_cached(&sql)?;
    let rows = stmt
        .query_map(params_from_iter(values), |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

/// 毫秒级精确文件名、已命名人物、相机型号与拍摄日期直查（即使历史库尚未重建 FTS 也能即刻命中）。
pub(crate) fn direct_metadata_and_people_hits(
    conn: &Connection,
    library_id: &str,
    query: &str,
    filters: &SearchFilters,
    max_candidates: usize,
    intent: QueryIntent,
    fts_hit_count: usize,
) -> Result<Vec<(String, &'static str, f32)>> {
    let q = query.trim().to_lowercase();
    if q.is_empty() {
        return Ok(Vec::new());
    }
    let mut hits = Vec::new();
    let terms: Vec<&str> = q
        .split_whitespace()
        .filter(|t| t.chars().count() >= 2)
        .take(4)
        .collect();
    let active_terms: Vec<&str> = if terms.len() >= 2 { terms } else { vec![q.as_str()] };
    let mut patterns: Vec<String> = Vec::with_capacity(active_terms.len() + 1);
    let full_pat = escape_like_pat(&q);
    patterns.push(full_pat);
    for &t in &active_terms {
        let p = escape_like_pat(t);
        if !patterns.contains(&p) {
            patterns.push(p);
        }
    }

    // 1. 预匹配命名人物 ID（单次查询并在词项间去重）：非人名查询直接跳过，命中则走索引驱动
    let matched_identities = find_matching_identities(conn, &patterns)?;
    let mut seen_ids = HashSet::new();
    let unique_identity_ids: Vec<&str> = matched_identities
        .iter()
        .filter(|(id, _)| seen_ids.insert(id.as_str()))
        .map(|(id, _)| id.as_str())
        .collect();
    if !unique_identity_ids.is_empty() {
        let (clauses, mut values) = build_filter_clauses(library_id, filters);
        let ids_json = serde_json::to_string(&unique_identity_ids)?;
        let p_ids = push_param(&mut values, SqlValue::Text(ids_json));
        let p_lim = push_param(&mut values, SqlValue::Integer(max_candidates as i64));
        let sql = format!(
            "WITH matched_people AS (
                 SELECT DISTINCT asset_id FROM analysis_face_observations
                 WHERE identity_id IN (SELECT value FROM json_each({p_ids}))
             )
             SELECT a.asset_id FROM matched_people mp
             JOIN logical_assets a ON a.asset_id = mp.asset_id
             WHERE {}
             ORDER BY {INSTANT_SQL} DESC, a.asset_id DESC LIMIT {p_lim}",
            clauses.join(" AND ")
        );
        let mut stmt = conn.prepare_cached(&sql)?;
        let rows = stmt.query_map(params_from_iter(values), |r| r.get::<_, String>(0))?;
        for aid in rows.flatten() {
            hits.push((aid, "person", 1.15));
        }
    }

    // 2. 文件名 / 相机型号 / 拍摄日期直查：自然语义跳过全表前置通配 LIKE；通用短词仅在含 ASCII/数字或 FTS5 命中不足时触发
    let run_metadata_like = match intent {
        QueryIntent::NaturalSemantic => false,
        QueryIntent::General => q.chars().any(|c| c.is_ascii_alphanumeric()) || fts_hit_count < 8,
        QueryIntent::ExactFilename | QueryIntent::StructuredMeta => true,
    };
    if run_metadata_like && q.chars().count() >= 2 {
        let (mut clauses, mut values) = build_filter_clauses(library_id, filters);
        let mut term_preds = Vec::new();
        for t in active_terms {
            let t_like = escape_like_pat(t);
            let term_ids: Vec<&str> = matched_identities
                .iter()
                .filter(|(_, name_low)| name_low.contains(t))
                .map(|(id, _)| id.as_str())
                .collect();
            let tp = push_param(&mut values, SqlValue::Text(t_like));
            if term_ids.is_empty() {
                term_preds.push(format!(
                    "(lower(a.primary_filename) LIKE {tp} ESCAPE '\\'
                      OR lower(coalesce(a.camera_make, '') || ' ' || coalesce(a.camera_model, '') || ' ' || coalesce(a.lens_model, '')) LIKE {tp} ESCAPE '\\'
                      OR coalesce(a.captured_at, '') LIKE {tp} ESCAPE '\\')"
                ));
            } else {
                let ids_json = serde_json::to_string(&term_ids)?;
                let p_tids = push_param(&mut values, SqlValue::Text(ids_json));
                term_preds.push(format!(
                    "(lower(a.primary_filename) LIKE {tp} ESCAPE '\\'
                      OR lower(coalesce(a.camera_make, '') || ' ' || coalesce(a.camera_model, '') || ' ' || coalesce(a.lens_model, '')) LIKE {tp} ESCAPE '\\'
                      OR coalesce(a.captured_at, '') LIKE {tp} ESCAPE '\\'
                      OR EXISTS (
                          SELECT 1 FROM analysis_face_observations o2
                          WHERE o2.asset_id = a.asset_id AND o2.identity_id IN (SELECT value FROM json_each({p_tids}))
                      ))"
                ));
            }
        }
        let p_lim = push_param(&mut values, SqlValue::Integer(max_candidates as i64));
        clauses.push(format!("({})", term_preds.join(" AND ")));
        let sql = format!(
            "SELECT a.asset_id, a.primary_filename FROM logical_assets a WHERE {}
             ORDER BY {INSTANT_SQL} DESC, a.asset_id DESC LIMIT {p_lim}",
            clauses.join(" AND ")
        );
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(params_from_iter(values), |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })?;
        for row in rows.flatten() {
            let (aid, fname) = row;
            let fn_low = fname.to_lowercase();
            if fn_low == q || fn_low.starts_with(&q) {
                hits.push((aid, "filename", 1.30));
            } else if fn_low.contains(&q) {
                hits.push((aid, "filename", 1.05));
            } else {
                hits.push((aid, "camera", 0.95));
            }
        }
    }
    Ok(hits)
}

pub(crate) fn fuzzy_rank_ids(
    conn: &Connection,
    library_id: &str,
    query: &str,
    filters: &SearchFilters,
    max_candidates: usize,
) -> Result<Vec<(String, f64)>> {
    let q_terms: Vec<String> = query
        .split_whitespace()
        .map(|t| t.to_ascii_lowercase())
        .filter(|t| t.chars().count() >= 2)
        .collect();
    if q_terms.is_empty() {
        return Ok(Vec::new());
    }

    let (clauses, values) = build_filter_clauses(library_id, filters);
    let sql = format!(
        "SELECT a.asset_id, a.primary_filename, COALESCE(a.location_label, ''), COALESCE(a.camera_model, '')
         FROM logical_assets a
         WHERE {} ORDER BY {INSTANT_SQL} DESC, a.asset_id DESC LIMIT 2000",
        clauses.join(" AND ")
    );
    let mut stmt = conn.prepare_cached(&sql)?;
    let candidates = stmt
        .query_map(params_from_iter(values), |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, String>(2)?,
                row.get::<_, String>(3)?,
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    if candidates.is_empty() {
        return Ok(Vec::new());
    }

    let ids: Vec<&str> = candidates.iter().map(|(id, _, _, _)| id.as_str()).collect();
    let ids_json = serde_json::to_string(&ids)?;
    let mut ocr_by_id: HashMap<String, String> = HashMap::new();
    let mut ocr_stmt = conn.prepare_cached(
        "SELECT s.asset_id, s.text_summary
         FROM asset_signals s
         WHERE s.signal_type = 'ocr_text'
           AND length(trim(coalesce(s.text_summary, ''))) > 0
           AND s.asset_id IN (SELECT value FROM json_each(?1))",
    )?;
    let mut ocr_rows = ocr_stmt.query([ids_json])?;
    while let Some(row) = ocr_rows.next()? {
        let aid: String = row.get(0)?;
        let text: String = row.get(1)?;
        let entry = ocr_by_id.entry(aid).or_default();
        if !entry.is_empty() {
            entry.push(' ');
        }
        entry.push_str(&text);
    }

    let mut scored: Vec<(String, f64)> = Vec::new();
    for (asset_id, fname, loc, model) in candidates {
        let ocr = ocr_by_id.get(&asset_id).map(String::as_str).unwrap_or("");
        let haystack = format!("{fname} {loc} {model} {ocr}").to_ascii_lowercase();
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
