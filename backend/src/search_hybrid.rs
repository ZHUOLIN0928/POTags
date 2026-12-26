use crate::{
    engine::asset_json_from_row,
    models::SearchFilters,
    query_ops::{attach_primary_abs_paths, push_param, ASSET_COLS, ASSET_JOIN, LIBRARY_SCOPE},
    search_direct::{build_filter_clauses, direct_metadata_and_people_hits, fuzzy_rank_ids},
    search_ranking::{
        adaptive_semantic_floor, classify_query_intent, match_meta_json, QueryIntent,
        ScoreAccumulator, ScoredCandidate,
    },
};
use anyhow::Result;
use rusqlite::{params_from_iter, types::Value as SqlValue, Connection};
use serde_json::Value;
use std::collections::{HashMap, HashSet};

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

    // ── Phase 1: 极速词法、加权 FTS5、精确元数据、人物姓名与用户标签（Deep 也保留快速通道以实现跨通道共振与准确判空） ──
    let (explicit_pos, explicit_rej) =
        crate::personal_search::query_explicit_user_tags(conn, library_id, trimmed)?;
    rejected_after.extend(explicit_rej);

    let mut fts_hit_count = 0usize;
    if let Some(expr) = fts_expr {
        let mut fts_hits = match fts_rank_ids(conn, library_id, expr, filters, max_candidates) {
            Ok(v) => v,
            Err(e) => {
                eprintln!("[search] FTS5 query failed: {e:#}");
                Vec::new()
            }
        };
        let mut base_strength = 0.92f32;
        // 若严格多词交集返回 0 命中（例如“海边 日落”中一词在 FTS、一词靠语义），回退到宽松 OR 由 BM25 排序
        if fts_hits.is_empty() {
            if let Some(relaxed) = crate::search_ranking::build_relaxed_fts_query(trimmed) {
                if relaxed != expr {
                    fts_hits = match fts_rank_ids(conn, library_id, &relaxed, filters, max_candidates) {
                        Ok(v) => v,
                        Err(e) => {
                            eprintln!("[search] relaxed FTS5 query failed: {e:#}");
                            Vec::new()
                        }
                    };
                    base_strength = 0.72;
                }
            }
        }
        fts_hit_count = fts_hits.len();
        for (rank, id) in fts_hits.into_iter().enumerate() {
            let strength = base_strength / (1.0 + (rank as f32) * 0.045);
            acc.add(id, "fts", strength);
        }
    }
    for (id, channel, strength) in direct_metadata_and_people_hits(
        conn,
        library_id,
        trimmed,
        filters,
        max_candidates,
        intent,
        fts_hit_count,
    )? {
        acc.add(id, channel, strength);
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

    let items = hydrate_assets_in_order(conn, library_id, &ranked, trimmed, precomputed_query_vec)?;
    Ok(HybridSearchOutput {
        items,
        total_matched,
        search_stage: phase.as_str(),
        has_more_phases,
        query_intent: intent.as_str(),
    })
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
    let mut stmt = conn.prepare_cached(&sql)?;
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
    let ids: Vec<&str> = candidates.iter().map(|(id, _)| id.as_str()).collect();
    let ids_json = serde_json::to_string(&ids)?;
    let j_ph = push_param(&mut values, SqlValue::Text(ids_json));
    clauses.push(format!("a.asset_id IN (SELECT value FROM json_each({j_ph}))"));
    let sql = format!("SELECT a.asset_id FROM logical_assets a WHERE {}", clauses.join(" AND "));
    let mut stmt = conn.prepare_cached(&sql)?;
    let set = stmt
        .query_map(params_from_iter(values), |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<HashSet<_>>>()?;
    Ok(set)
}

fn hydrate_assets_in_order(
    conn: &Connection,
    library_id: &str,
    ranked: &[(String, ScoredCandidate)],
    query: &str,
    query_vec: Option<&[f32]>,
) -> Result<Vec<Value>> {
    if ranked.is_empty() {
        return Ok(Vec::new());
    }
    // Recheck library/visibility at hydration; a WAL writer may change them after ranking.
    let ids: Vec<&str> = ranked.iter().map(|(id, _)| id.as_str()).collect();
    let ids_json = serde_json::to_string(&ids)?;
    let sql = format!(
        "SELECT {ASSET_COLS} FROM logical_assets a {ASSET_JOIN}
         WHERE a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE}
           AND a.asset_id IN (SELECT value FROM json_each(?2))
         GROUP BY a.asset_id"
    );
    let mut stmt = conn.prepare_cached(&sql)?;
    let mut map: HashMap<String, Value> = HashMap::new();
    let mut video_ids: Vec<String> = Vec::new();
    let mut rows = stmt.query(rusqlite::params![library_id, ids_json])?;
    while let Some(row) = rows.next()? {
        let item = asset_json_from_row(row)?;
        if let Some(id) = item["asset_id"].as_str().map(str::to_string) {
            if item["media_kind"] == "video" {
                video_ids.push(id.clone());
            }
            map.insert(id, item);
        }
    }
    if !video_ids.is_empty() {
        let mut video_hits = batch_load_video_matches(conn, library_id, &video_ids, query);
        let missing_ids: Vec<String> = video_ids
            .iter()
            .filter(|id| !video_hits.contains_key(*id))
            .cloned()
            .collect();
        if !missing_ids.is_empty() {
            if let Some(qvec) = query_vec {
                let sem_hits = batch_semantic_video_fallback(conn, library_id, &missing_ids, qvec);
                video_hits.extend(sem_hits);
            }
        }
        for id in video_ids {
            if let (Some((primary, jumps)), Some(obj)) = (video_hits.remove(&id), map.get_mut(&id).and_then(Value::as_object_mut)) {
                obj.insert("matched_segment".into(), primary);
                obj.insert("matched_segments".into(), Value::Array(jumps));
            }
        }
    }
    let mut items: Vec<Value> = ranked
        .iter()
        .filter_map(|(id, cand)| {
            let mut item = map.remove(id)?;
            if let Some(obj) = item.as_object_mut() {
                obj.insert("match_meta".into(), match_meta_json(cand));
            }
            Some(item)
        })
        .collect();
    attach_primary_abs_paths(conn, &mut items)?;
    Ok(items)
}

fn batch_semantic_video_fallback(
    conn: &Connection,
    library_id: &str,
    video_ids: &[String],
    qvec: &[f32],
) -> HashMap<String, (Value, Vec<Value>)> {
    const MIN_SEG_SCORE: f32 = 0.045;
    let mut out = HashMap::new();
    if video_ids.is_empty() || qvec.is_empty() {
        return out;
    }
    let best_by_id: HashMap<String, (u64, u64, f32)> = if let Some(cached) =
        crate::video_segment_vectors::best_cached_segments_for_lib_batch(
            conn, library_id, video_ids, qvec, MIN_SEG_SCORE,
        ) {
        cached
            .into_iter()
            .map(|(k, v)| (k, (v.start_ms, v.end_ms, v.score)))
            .collect()
    } else {
        let mut best: HashMap<String, (u64, u64, f32)> = HashMap::new();
        let Ok(ids_json) = serde_json::to_string(video_ids) else {
            return out;
        };
        if let Ok(mut stmt) = conn.prepare_cached(
            "SELECT s.asset_id, s.start_ms, s.end_ms, s.vector_blob
             FROM analysis_video_segments s
             JOIN logical_assets a ON a.asset_id = s.asset_id
             WHERE s.asset_id IN (SELECT value FROM json_each(?1))
               AND a.is_deleted = 0 AND a.vault_state = 'none'
               AND s.vector_blob IS NOT NULL",
        ) {
            if let Ok(mut rows) = stmt.query([ids_json]) {
                while let Ok(Some(row)) = rows.next() {
                    let (Ok(aid), Ok(s), Ok(e)) =
                        (row.get::<_, String>(0), row.get::<_, i64>(1), row.get::<_, i64>(2))
                    else {
                        continue;
                    };
                    let Some(blob) = row.get_ref(3).ok().and_then(|r| r.as_blob().ok()) else {
                        continue;
                    };
                    let score = crate::siglip2_vectors::dot_product_le_bytes(qvec, blob);
                    if e >= s && s >= 0 && score.is_finite() && score >= MIN_SEG_SCORE {
                        let (su, eu) = (s as u64, e as u64);
                        best.entry(aid)
                            .and_modify(|cur| {
                                if score > cur.2 {
                                    *cur = (su, eu, score);
                                }
                            })
                            .or_insert((su, eu, score));
                    }
                }
            }
        }
        best
    };
    for (aid, (s, e, score)) in best_by_id {
        if e >= s && score.is_finite() {
            out.insert(
                aid,
                (
                    serde_json::json!({ "start_ms": s, "end_ms": e, "source": "video_semantic", "score": (score * 1000.0).round() / 1000.0 }),
                    vec![serde_json::json!({ "start_ms": s, "end_ms": e, "seek_ms": s, "source": "video_semantic" })],
                ),
            );
        }
    }
    out
}

fn batch_load_video_matches(
    conn: &Connection,
    library_id: &str,
    video_ids: &[String],
    query: &str,
) -> HashMap<String, (Value, Vec<Value>)> {
    let strip_low = |text: &str| -> String {
        text.chars().filter(|c| c.is_alphanumeric() || c.is_whitespace()).flat_map(char::to_lowercase).collect()
    };
    let mut terms = Vec::new();
    for raw in query.split_whitespace() {
        let cleaned = strip_low(raw);
        let t = cleaned.trim();
        if t.is_empty() { continue; }
        terms.push(t.to_string());
        let cjk: Vec<char> = t.chars().filter(|c| matches!(c, '\u{3400}'..='\u{9fff}' | '\u{20000}'..='\u{323af}')).collect();
        if cjk.len() >= 4 && cjk.len() == t.chars().count() {
            for win in cjk.windows(2).take(8) {
                let bg: String = win.iter().collect();
                if !terms.contains(&bg) { terms.push(bg); }
            }
        }
    }
    let mut out = HashMap::new();
    let Ok(ids_json) = serde_json::to_string(video_ids) else { return out; };
    if terms.is_empty() { return out; }
    let mut hits_by_id: HashMap<String, Vec<((bool, usize), u64, u64, u64, &'static str, String)>> = HashMap::new();
    let push_hit = |list: &mut Vec<((bool, usize), u64, u64, u64, &'static str, String)>, item: ((bool, usize), u64, u64, u64, &'static str, String)| {
        if let Some(i) = list.iter().position(|h| h.3 == item.3) {
            if list[i].0 >= item.0 { return; }
            list.remove(i);
        }
        let pos = list.partition_point(|h| h.0 >= item.0);
        if pos < 5 { list.insert(pos, item); list.truncate(5); }
    };
    if let Ok(mut stmt) = conn.prepare_cached(
        "SELECT t.asset_id, t.start_ms, t.end_ms, t.text FROM analysis_video_transcripts t
         JOIN logical_assets a ON a.asset_id = t.asset_id AND a.origin_library_id = t.library_id
         WHERE t.library_id = ?2 AND t.asset_id IN (SELECT value FROM json_each(?1))
           AND a.is_deleted = 0 AND a.vault_state = 'none' AND a.media_kind = 'video'
           AND t.start_ms >= 0 AND t.end_ms >= t.start_ms ORDER BY t.asset_id ASC, t.segment_idx ASC",
    ) {
        if let Ok(mut rows) = stmt.query(rusqlite::params![ids_json, library_id]) {
            while let Ok(Some(row)) = rows.next() {
                let (Ok(aid), Ok(s), Ok(e), Ok(text)) = (row.get::<_, String>(0), row.get::<_, u64>(1), row.get::<_, u64>(2), row.get::<_, String>(3)) else { continue; };
                let norm = strip_low(&text);
                let compact: String = norm.chars().filter(|c| !c.is_whitespace()).collect();
                let cnt = terms.iter().filter(|t| norm.contains(t.as_str()) || compact.contains(t.as_str())).count();
                if cnt > 0 { push_hit(hits_by_id.entry(aid).or_default(), ((true, cnt), s, e, s, "asr_transcript", text)); }
            }
        }
    }
    if let Ok(mut stmt) = conn.prepare_cached(
        "SELECT s.asset_id, s.start_ms, s.end_ms, s.keyframe_ms, s.ocr_text, s.objects_json FROM analysis_video_segments s
         JOIN logical_assets a ON a.asset_id = s.asset_id AND a.origin_library_id = s.library_id
         WHERE s.library_id = ?2 AND s.asset_id IN (SELECT value FROM json_each(?1))
           AND a.is_deleted = 0 AND a.vault_state = 'none' AND a.media_kind = 'video'
           AND s.start_ms >= 0 AND s.end_ms >= s.start_ms ORDER BY s.asset_id ASC, s.segment_idx ASC",
    ) {
        if let Ok(mut rows) = stmt.query(rusqlite::params![ids_json, library_id]) {
            while let Ok(Some(row)) = rows.next() {
                let (Ok(aid), Ok(s), Ok(e), Ok(ocr), Ok(objs)) = (row.get::<_, String>(0), row.get::<_, u64>(1), row.get::<_, u64>(2), row.get::<_, String>(4), row.get::<_, String>(5)) else { continue; };
                if hits_by_id.get(&aid).is_some_and(|v| v.len() >= 5) { continue; }
                let hay = strip_low(&format!("{ocr} {objs}"));
                let cnt = terms.iter().filter(|t| hay.contains(t.as_str())).count();
                if cnt > 0 {
                    let seek = row.get::<_, u64>(3).ok().filter(|ms| (s..e).contains(ms)).unwrap_or(s);
                    let snippet = if ocr.is_empty() { objs } else { ocr };
                    push_hit(hits_by_id.entry(aid).or_default(), ((false, cnt), s, e, seek, "video_ocr_object", snippet));
                }
            }
        }
    }
    for (aid, list) in hits_by_id {
        if let Some(first) = list.first() {
            let primary = serde_json::json!({ "start_ms": first.1, "end_ms": first.2, "source": first.4, "snippet": first.5 });
            let jumps = list.iter().map(|h| serde_json::json!({ "source": h.4, "start_ms": h.1, "end_ms": h.2, "seek_ms": h.3 })).collect();
            out.insert(aid, (primary, jumps));
        }
    }
    out
}
