use crate::{
    engine::asset_json_from_row,
    models::SearchFilters,
    query_ops::{apply_date_bounds, push_clause, push_param, ASSET_COLS, ASSET_JOIN, LIBRARY_SCOPE, OCR_SQL},
    search_ranking::{
        adaptive_semantic_floor, best_fuzzy_match, classify_query_intent, match_meta_json,
        QueryIntent, ScoreAccumulator, ScoredCandidate,
    },
};
use anyhow::Result;
use rusqlite::{params_from_iter, types::Value as SqlValue, Connection};
use serde_json::Value;
use std::collections::{HashMap, HashSet};

const FUZZY_MIN_SCORE: f64 = 0.78;
const SEMANTIC_HARD_FLOOR: f32 = 0.055;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SearchPhase {
    Fast,
    Deep,
    All,
}

impl SearchPhase {
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "fast" => Self::Fast,
            "deep" => Self::Deep,
            _ => Self::All,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Fast => "fast",
            Self::Deep => "deep",
            Self::All => "all",
        }
    }
}

pub struct HybridSearchOutput {
    pub items: Vec<Value>,
    pub total_matched: i64,
    pub search_stage: &'static str,
    pub has_more_phases: bool,
    pub query_intent: &'static str,
}

/// 检查当前库是否值得发起第二阶段异步深度语义检索（用于 `phase = "fast"` 秒出首屏后决定是否异步追补）。
pub fn has_deep_search_capability(conn: &Connection, library_id: &str, query: &str) -> bool {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return false;
    }
    #[cfg(target_os = "macos")]
    {
        if crate::siglip2::text_available() {
            let has_vec: i64 = conn
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM analysis_semantic_vectors WHERE library_id = ?1 LIMIT 1)",
                    [library_id],
                    |r| r.get(0),
                )
                .unwrap_or(0);
            if has_vec == 1 {
                return true;
            }
        }
    }
    let has_concepts: i64 = conn
        .query_row(
            "SELECT EXISTS(SELECT 1 FROM analysis_personal_concepts WHERE library_id = ?1 LIMIT 1)",
            [library_id],
            |r| r.get(0),
        )
        .unwrap_or(0);
    has_concepts == 1
}

/// 分阶段 + 动态匹配度权重混合检索：
/// - `Fast`：毫秒级精确文件名 / 人物名 / 相机与时间 / 加权 FTS5 / 用户显式标签；
/// - `Deep`：锁外预计算的 SigLIP2 开放语义向量（内存矩阵缓存 + 自适应噪声截断）+ 个人原型 + 必要模糊容错；
/// - `All`：双阶段融合直出（兼容存量 RPC 与 MCP）。
pub fn hybrid_search_phased(
    conn: &Connection,
    library_id: &str,
    query: &str,
    fts_expr: Option<&str>,
    filters: &SearchFilters,
    limit: i64,
    phase: SearchPhase,
    precomputed_query_vec: Option<&[f32]>,
) -> Result<HybridSearchOutput> {
    let trimmed = query.trim();
    let intent = classify_query_intent(trimmed);
    let max_candidates = (limit.clamp(1, 500) as usize * 3).max(60);
    let mut acc = ScoreAccumulator::new(intent);
    let mut rejected_after: HashSet<String> = HashSet::new();

    // 始终优先加载显式用户正/负标签（毫秒级，既支撑 Fast 强置顶又保证 Deep 严防否决项回流）
    let (explicit_pos, explicit_rej) = query_explicit_user_tags(conn, library_id, trimmed)?;
    rejected_after.extend(explicit_rej);

    // ── Phase 1: 极速词法、精确元数据、人物姓名与用户标签（Deep 也保留快速通道以实现跨通道共振与准确判空） ──
    for (id, channel, strength) in direct_metadata_and_people_hits(conn, library_id, trimmed, filters, max_candidates)? {
        acc.add(id, channel, strength);
    }
    if let Some(expr) = fts_expr {
        let mut fts_hits = fts_rank_ids(conn, library_id, expr, filters, max_candidates)?;
        let mut base_strength = 0.92f32;
        // 若严格多词 AND 交集返回 0 命中（例如“海边 日落”中一词在 FTS、一词靠语义），回退到 OR 由 BM25 排序
        if fts_hits.is_empty() && expr.contains(" AND ") {
            if let Some(relaxed) = crate::search_ranking::build_relaxed_fts_query(trimmed) {
                fts_hits = fts_rank_ids(conn, library_id, &relaxed, filters, max_candidates)?;
                base_strength = 0.72;
            }
        }
        for (rank, id) in fts_hits.into_iter().enumerate() {
            let strength = base_strength / (1.0 + (rank as f32) * 0.045);
            acc.add(id, "fts", strength);
        }
    }
    if !explicit_pos.is_empty() {
        let pairs: Vec<(String, f32)> = explicit_pos.into_iter().map(|id| (id, 1.0)).collect();
        let allowed = filter_eligible_ids(conn, library_id, filters, &pairs)?;
        for (id, _) in pairs {
            if allowed.contains(&id) {
                acc.add(id, "user_tag", 1.15);
            }
        }
    }

    // ── Phase 2: 开放语义向量（内存矩阵缓存 + 自适应噪声截断）、个人原型与模糊兜底 ──
    if matches!(phase, SearchPhase::Deep | SearchPhase::All) {
        if let Some(qvec) = precomputed_query_vec {
            if let Ok((sem_hits, mean, std_dev)) = crate::siglip2_vectors::search_vectors_with_stats(
                conn,
                library_id,
                qvec,
                SEMANTIC_HARD_FLOOR,
                max_candidates,
            ) {
                if let Some(&(_, top1)) = sem_hits.first() {
                    let dyn_floor = if sem_hits.len() >= 12 {
                        adaptive_semantic_floor(top1, mean, std_dev)
                    } else {
                        SEMANTIC_HARD_FLOOR
                    };
                    let filtered_hits: Vec<(String, f32)> = sem_hits
                        .into_iter()
                        .filter(|(_, s)| *s >= dyn_floor)
                        .collect();
                    let allowed = filter_eligible_ids(conn, library_id, filters, &filtered_hits)?;
                    let denom = (top1 - dyn_floor).max(0.04);
                    for (rank, (id, sim)) in filtered_hits.into_iter().enumerate() {
                        if allowed.contains(&id) {
                            let rel = ((sim - dyn_floor) / denom).clamp(0.0, 1.0);
                            let rank_decay = 1.0 / (1.0 + (rank as f32) * 0.03);
                            let strength = (0.45 + 0.55 * rel) * rank_decay;
                            acc.add(id, "semantic", strength);
                        }
                    }
                }
            }
        }

        if !trimmed.is_empty() {
            if let Ok(proto_hits) = crate::personal_concepts::search_personal_concepts_with_rejections(
                conn,
                library_id,
                trimmed,
                &rejected_after,
                max_candidates,
            ) {
                if !proto_hits.is_empty() {
                    let allowed = filter_eligible_ids(conn, library_id, filters, &proto_hits)?;
                    for (rank, (id, sim)) in proto_hits.into_iter().enumerate() {
                        if allowed.contains(&id) {
                            let strength = (0.60 + 0.45 * sim.clamp(0.0, 1.0)) / (1.0 + rank as f32 * 0.03);
                            acc.add(id, "personal", strength);
                        }
                    }
                }
            }
        }

        // 仅在结果稀缺时触发模糊容错兜底
        if !trimmed.is_empty() && acc.len() < (limit as usize).min(12) {
            let fuzzy_ids = fuzzy_rank_ids(conn, library_id, trimmed, filters, max_candidates)?;
            for (rank, (id, sim)) in fuzzy_ids.into_iter().enumerate() {
                let strength = (sim as f32) / (1.0 + rank as f32 * 0.05);
                acc.add(id, "fuzzy", strength);
            }
        }
    }

    acc.remove_rejected(&rejected_after);

    let has_more_phases = match phase {
        SearchPhase::Fast => {
            let skip_deep = intent == QueryIntent::ExactFilename && acc.len() >= 1;
            !skip_deep && has_deep_search_capability(conn, library_id, trimmed)
        }
        SearchPhase::Deep | SearchPhase::All => false,
    };

    if acc.is_empty() {
        return Ok(HybridSearchOutput {
            items: Vec::new(),
            total_matched: 0,
            search_stage: phase.as_str(),
            has_more_phases,
            query_intent: intent.as_str(),
        });
    }

    let mut ranked = acc.finalize();
    let total_matched = ranked.len() as i64;
    ranked.truncate(limit.clamp(1, 500) as usize);

    let items = hydrate_assets_in_order(conn, &ranked, trimmed, precomputed_query_vec)?;
    Ok(HybridSearchOutput {
        items,
        total_matched,
        search_stage: phase.as_str(),
        has_more_phases,
        query_intent: intent.as_str(),
    })
}

fn query_explicit_user_tags(
    conn: &Connection,
    library_id: &str,
    query: &str,
) -> Result<(HashSet<String>, HashSet<String>)> {
    let q = query.trim().to_lowercase();
    let mut pos = HashSet::new();
    let mut rej = HashSet::new();
    if q.is_empty() {
        return Ok((pos, rej));
    }
    let q_len = q.chars().count();
    let mut stmt = conn.prepare(&format!(
        "SELECT u.asset_id, u.tag, u.polarity
         FROM analysis_user_tags u
         JOIN logical_assets a ON a.asset_id = u.asset_id
         WHERE u.tag != '__note__'
           AND (lower(u.tag) = ?2 OR instr(?2, lower(u.tag)) > 0 OR instr(lower(u.tag), ?2) > 0)
           AND a.is_deleted = 0 AND a.vault_state = 'none'
           AND {LIBRARY_SCOPE}"
    ))?;
    let mut rows = stmt.query(rusqlite::params![library_id, q])?;
    while let Some(row) = rows.next()? {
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
                pos.insert(aid);
            } else if pol < 0 {
                rej.insert(aid);
            }
        }
    }
    Ok((pos, rej))
}

/// 毫秒级精确文件名、已命名人物、相机型号与拍摄日期直查（即使历史库尚未重建 FTS 也能即刻命中）。
fn direct_metadata_and_people_hits(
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

    // 1. 精确/包含人物姓名直查（支持完整查询或任一长词命中，按拍摄时间倒序截取）
    {
        let (mut clauses, mut values) = build_filter_clauses(library_id, filters);
        let p_like = push_param(&mut values, SqlValue::Text(like_pat.clone()));
        let p_lim = push_param(&mut values, SqlValue::Integer(max_candidates as i64));
        clauses.push(format!(
            "EXISTS (
                SELECT 1 FROM analysis_face_observations o
                JOIN analysis_face_identities i ON i.identity_id = o.identity_id
                WHERE o.asset_id = a.asset_id
                  AND i.display_name IS NOT NULL
                  AND lower(i.display_name) LIKE {p_like} ESCAPE '\\'
            )"
        ));
        let sql = format!(
            "SELECT a.asset_id FROM logical_assets a WHERE {}
             ORDER BY COALESCE(a.captured_at, a.imported_at) DESC, a.asset_id ASC LIMIT {p_lim}",
            clauses.join(" AND ")
        );
        let mut stmt = conn.prepare(&sql)?;
        let rows = stmt.query_map(params_from_iter(values), |r| r.get::<_, String>(0))?;
        for aid in rows.flatten() {
            hits.push((aid, "person", 1.15));
        }
    }

    // 2. 文件名 / 相机型号 / 拍摄日期直查（多词联合时要求每个长词分别匹配元数据或人物名）
    if q.chars().count() >= 2 {
        let (mut clauses, mut values) = build_filter_clauses(library_id, filters);
        let mut term_preds = Vec::new();
        let active_terms: Vec<&str> = if terms.len() >= 2 { terms } else { vec![q.as_str()] };
        for t in active_terms {
            let tp = push_param(&mut values, SqlValue::Text(format!("%{}%", t.replace('%', "\\%").replace('_', "\\_"))));
            term_preds.push(format!(
                "(lower(a.primary_filename) LIKE {tp} ESCAPE '\\'
                  OR lower(coalesce(a.camera_make, '') || ' ' || coalesce(a.camera_model, '') || ' ' || coalesce(a.lens_model, '')) LIKE {tp} ESCAPE '\\'
                  OR coalesce(a.captured_at, '') LIKE {tp} ESCAPE '\\'
                  OR EXISTS (
                      SELECT 1 FROM analysis_face_observations o2
                      JOIN analysis_face_identities i2 ON i2.identity_id = o2.identity_id
                      WHERE o2.asset_id = a.asset_id AND i2.display_name IS NOT NULL AND lower(i2.display_name) LIKE {tp} ESCAPE '\\'
                  ))"
            ));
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
    apply_date_bounds(&mut clauses, &mut values, filters);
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
    // 按列加权 BM25：文件名(10) / 标签人名相机(8) / 地点(6) / AI来源(5) > OCR 长文本(4)
    let sql = format!(
        "SELECT a.asset_id FROM fts_asset_search f
         JOIN logical_assets a ON a.asset_id = f.asset_id
         WHERE {} ORDER BY bm25(fts_asset_search, 0.0, 10.0, 6.0, 4.0, 5.0, 8.0) ASC LIMIT {l_ph}",
        clauses.join(" AND ")
    );
    let mut stmt = conn.prepare(&sql)?;
    let raw_ids = stmt
        .query_map(params_from_iter(values), |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let mut seen = HashSet::new();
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

fn filter_eligible_ids(
    conn: &Connection,
    library_id: &str,
    filters: &SearchFilters,
    candidates: &[(String, f32)],
) -> Result<HashSet<String>> {
    if candidates.is_empty() {
        return Ok(HashSet::new());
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
        .collect::<rusqlite::Result<HashSet<_>>>()?;
    Ok(set)
}

fn hydrate_assets_in_order(
    conn: &Connection,
    ranked: &[(String, ScoredCandidate)],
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
    Ok(ranked
        .iter()
        .filter_map(|(id, cand)| {
            let mut item = map.remove(id)?;
            if let Some(obj) = item.as_object_mut() {
                obj.insert("match_meta".into(), match_meta_json(cand));
            }
            Some(item)
        })
        .collect())
}
