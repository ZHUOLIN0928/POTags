//! 混合检索直查与模糊兜底子模块：
//! - 预匹配命名人物 ID 后走 `analysis_face_observations` 索引驱动，避免非人名查询扫描全库人脸表；
//! - 保持 `search_hybrid.rs` 单一职责与行数充裕。
use crate::{
    models::SearchFilters,
    query_ops::{apply_date_bounds, push_clause, push_param, LIBRARY_SCOPE, OCR_SQL},
    search_ranking::best_fuzzy_match,
};
use anyhow::Result;
use rusqlite::{params_from_iter, types::Value as SqlValue, Connection};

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

fn find_matching_identity_ids(conn: &Connection, like_pat: &str) -> Result<Vec<String>> {
    let mut stmt = conn.prepare_cached(
        "SELECT identity_id FROM analysis_face_identities
         WHERE display_name IS NOT NULL AND lower(display_name) LIKE ?1 ESCAPE '\\'
         LIMIT 32",
    )?;
    let ids = stmt
        .query_map([like_pat], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(ids)
}

/// 毫秒级精确文件名、已命名人物、相机型号与拍摄日期直查（即使历史库尚未重建 FTS 也能即刻命中）。
pub(crate) fn direct_metadata_and_people_hits(
    conn: &Connection,
    library_id: &str,
    query: &str,
    filters: &SearchFilters,
    max_candidates: usize,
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
    let like_pat = format!("%{}%", q.replace('%', "\\%").replace('_', "\\_"));

    // 1. 预匹配命名人物 ID：非人名查询直接 0 成本跳过，命中则走 analysis_face_observations 索引驱动
    let matched_ids = find_matching_identity_ids(conn, &like_pat)?;
    if !matched_ids.is_empty() {
        let (clauses, mut values) = build_filter_clauses(library_id, filters);
        let id_phs: Vec<String> = matched_ids
            .into_iter()
            .map(|id| push_param(&mut values, SqlValue::Text(id)))
            .collect();
        let p_lim = push_param(&mut values, SqlValue::Integer(max_candidates as i64));
        let sql = format!(
            "WITH matched_people AS (
                 SELECT DISTINCT asset_id FROM analysis_face_observations
                 WHERE identity_id IN ({})
             )
             SELECT a.asset_id FROM matched_people mp
             JOIN logical_assets a ON a.asset_id = mp.asset_id
             WHERE {}
             ORDER BY COALESCE(a.captured_at, a.imported_at) DESC, a.asset_id ASC LIMIT {p_lim}",
            id_phs.join(","),
            clauses.join(" AND ")
        );
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(params_from_iter(values), |r| r.get::<_, String>(0))?;
        for aid in rows.flatten() {
            hits.push((aid, "person", 1.15));
        }
    }

    // 2. 文件名 / 相机型号 / 拍摄日期直查（仅当词项确实命中人物姓名时才拼接人脸 EXISTS，避免全表逐行查人脸表）
    if q.chars().count() >= 2 {
        let (mut clauses, mut values) = build_filter_clauses(library_id, filters);
        let mut term_preds = Vec::new();
        let active_terms: Vec<&str> = if terms.len() >= 2 { terms } else { vec![q.as_str()] };
        for t in active_terms {
            let t_like = format!("%{}%", t.replace('%', "\\%").replace('_', "\\_"));
            let term_ids = find_matching_identity_ids(conn, &t_like)?;
            let tp = push_param(&mut values, SqlValue::Text(t_like));
            if term_ids.is_empty() {
                term_preds.push(format!(
                    "(lower(a.primary_filename) LIKE {tp} ESCAPE '\\'
                      OR lower(coalesce(a.camera_make, '') || ' ' || coalesce(a.camera_model, '') || ' ' || coalesce(a.lens_model, '')) LIKE {tp} ESCAPE '\\'
                      OR coalesce(a.captured_at, '') LIKE {tp} ESCAPE '\\')"
                ));
            } else {
                let id_phs: Vec<String> = term_ids
                    .into_iter()
                    .map(|id| push_param(&mut values, SqlValue::Text(id)))
                    .collect();
                term_preds.push(format!(
                    "(lower(a.primary_filename) LIKE {tp} ESCAPE '\\'
                      OR lower(coalesce(a.camera_make, '') || ' ' || coalesce(a.camera_model, '') || ' ' || coalesce(a.lens_model, '')) LIKE {tp} ESCAPE '\\'
                      OR coalesce(a.captured_at, '') LIKE {tp} ESCAPE '\\'
                      OR EXISTS (
                          SELECT 1 FROM analysis_face_observations o2
                          WHERE o2.asset_id = a.asset_id AND o2.identity_id IN ({})
                      ))",
                    id_phs.join(",")
                ));
            }
        }
        let p_lim = push_param(&mut values, SqlValue::Integer(max_candidates as i64));
        clauses.push(format!("({})", term_preds.join(" AND ")));
        let sql = format!(
            "SELECT a.asset_id, a.primary_filename FROM logical_assets a WHERE {}
             ORDER BY COALESCE(a.captured_at, a.imported_at) DESC, a.asset_id ASC LIMIT {p_lim}",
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
    let (clauses, values) = build_filter_clauses(library_id, filters);
    let sql = format!(
        "SELECT a.asset_id, a.primary_filename, COALESCE(a.location_label, ''),
                COALESCE(a.camera_model, ''),
                COALESCE((SELECT group_concat(s.text_summary, ' ') FROM asset_signals s
                          WHERE s.asset_id = a.asset_id AND s.signal_type = 'ocr_text'
                            AND length(trim(coalesce(s.text_summary, ''))) > 0), '')
         FROM logical_assets a
         WHERE {} ORDER BY COALESCE(a.captured_at, a.imported_at) DESC LIMIT 2000",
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
            "{} {} {} {}",
            row.get::<_, String>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, String>(3)?,
            row.get::<_, String>(4)?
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
