use crate::{
    db::Database,
    engine::{asset_json_from_row, Engine},
    models::*,
};
use anyhow::{anyhow, Result};
use rusqlite::{params_from_iter, types::Value as SqlValue, Connection, OptionalExtension};
use serde_json::{json, Value};

pub(crate) const ASSET_COLS: &str = "a.asset_id, a.origin_library_id, a.media_kind, a.primary_filename,
    a.captured_at, a.imported_at, a.width, a.height, a.duration_ms, a.location_label,
    a.camera_make, a.camera_model, a.thumb_rel_path, a.is_favorite, a.rating, a.ai_provenance_kind,
    COALESCE(MAX(CASE WHEN r.is_online = 1 THEN 1 ELSE 0 END), 0),
    CASE
        WHEN COUNT(f.file_id) > 0
             AND MIN(CASE WHEN f.hash_state = 'verified' THEN 1 ELSE 0 END) = 1 THEN 'verified'
        WHEN COUNT(f.file_id) > 0
             AND MIN(CASE WHEN f.hash_state = 'missing' THEN 1 ELSE 0 END) = 1 THEN 'missing'
        ELSE 'pending'
    END";

// Compare absolute instants. Plain EXIF timestamps are floating calendar
// values; preserve their wall fields until the user confirms an offset.
// Keep in sync with idx_clock_instant in the schema.
pub(crate) const INSTANT_SQL: &str =
    "CASE WHEN COALESCE(a.captured_at, a.imported_at) GLOB '[0-9][0-9][0-9][0-9]*' THEN \
        julianday(replace(substr(COALESCE(a.captured_at, a.imported_at), 1, 10), ':', '-') \
        || replace(substr(COALESCE(a.captured_at, a.imported_at), 11), ' ', 'T')) END";

pub(crate) fn apply_date_bounds(
    clauses: &mut Vec<String>, values: &mut Vec<SqlValue>, filters: &SearchFilters,
) {
    if let Some(from) = filters.date_from.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        let bind = push_param(values, SqlValue::Text(from.to_owned()));
        clauses.push(format!("{INSTANT_SQL} >= julianday({bind})"));
    }
    if let Some(to) = filters.date_to.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        let bind = push_param(values, SqlValue::Text(to.to_owned()));
        clauses.push(if to.len() == 10 {
            format!("{INSTANT_SQL} < julianday({bind}) + 1")
        } else {
            format!("{INSTANT_SQL} <= julianday({bind})")
        });
    }
}

pub(crate) const ASSET_JOIN: &str = "LEFT JOIN file_instances f ON f.asset_id = a.asset_id \
    LEFT JOIN watch_roots r ON r.root_id = f.watch_root_id";
pub(crate) const LIBRARY_SCOPE: &str = "a.origin_library_id IN (SELECT ?1 UNION ALL \
    SELECT l.library_id FROM libraries l WHERE l.merge_state = 'merged_attached' \
    AND EXISTS (SELECT 1 FROM libraries p WHERE p.library_id = ?1 AND p.is_primary = 1))";
const ONLINE_SQL: &str = "EXISTS (SELECT 1 FROM file_instances fi JOIN watch_roots wr \
    ON wr.root_id = fi.watch_root_id WHERE fi.asset_id = a.asset_id AND wr.is_online = 1)";
pub(crate) const OCR_SQL: &str = "EXISTS (SELECT 1 FROM asset_signals s WHERE s.asset_id = a.asset_id \
    AND s.signal_type = 'ocr_text' AND length(trim(coalesce(s.text_summary, ''))) > 0)";

pub(crate) const SMART_ALBUMS: [(&str, &str, &str, &str); 12] = [
    ("smart-photos", "照片", "photo", "a.media_kind IN ('photo', 'live_photo')"),
    ("smart-videos", "视频", "video", "a.media_kind = 'video'"),
    ("smart-recent", "最近导入", "clock", "1 = 1"),
    ("smart-camera", "相机原片", "camera", "a.ai_provenance_kind IN ('camera_original', 'c2pa_verified')"),
    ("smart-ai-generated", "AI 生成", "sparkles", "a.ai_provenance_kind IN ('ai_generated', 'ai_assisted')"),
    ("smart-has-ocr", "含文字与票据", "text.viewfinder", OCR_SQL),
    ("smart-offline", "离线原片", "externaldrive.badge.minus", "NOT EXISTS (SELECT 1 FROM file_instances fi JOIN watch_roots wr ON wr.root_id = fi.watch_root_id WHERE fi.asset_id = a.asset_id AND wr.is_online = 1)"),
    ("smart-favorites", "个人收藏", "heart", "a.is_favorite = 1"),
    ("smart-duplicates", "重复照片", "square.on.square", "EXISTS (SELECT 1 FROM asset_signals s WHERE s.asset_id = a.asset_id AND s.signal_type = 'phash' AND json_extract(s.payload_json, '$.is_duplicate') = 1)"),
    ("smart-blurry", "模糊照片", "aqi.medium", "EXISTS (SELECT 1 FROM asset_signals s WHERE s.asset_id = a.asset_id AND s.signal_type = 'quality_score' AND json_extract(s.payload_json, '$.is_blurry') = 1)"),
    ("smart-documents-receipts", "票据与证件", "doc.text.viewfinder", "EXISTS (SELECT 1 FROM asset_signals s WHERE s.asset_id = a.asset_id AND s.extractor_name = 'potags_privacy_guard' AND json_extract(s.payload_json, '$.is_document_or_receipt') = 1)"),
    ("smart-privacy-review", "待检私密建议", "lock.shield", "EXISTS (SELECT 1 FROM asset_signals s WHERE s.asset_id = a.asset_id AND s.extractor_name = 'potags_privacy_guard' AND json_extract(s.payload_json, '$.suggest_vault') = 1)"),
];

pub(crate) fn ensure_library(db: &Database, library_id: &str) -> Result<()> {
    if !db.library_exists(library_id)? {
        return Err(anyhow!("LIBRARY_NOT_FOUND"));
    }
    Ok(())
}

pub(crate) fn ensure_library_conn(conn: &Connection, library_id: &str) -> Result<()> {
    let exists = conn
        .query_row("SELECT 1 FROM libraries WHERE library_id = ?1", [library_id], |_| Ok(()))
        .optional()?
        .is_some();
    if !exists {
        return Err(anyhow!("LIBRARY_NOT_FOUND"));
    }
    Ok(())
}

fn build_fts_query(query: &str) -> Option<String> {
    crate::search_ranking::build_safe_fts_query(query)
}

pub(crate) fn push_param(values: &mut Vec<SqlValue>, value: SqlValue) -> String {
    values.push(value);
    format!("?{}", values.len())
}

pub(crate) fn push_clause(
    clauses: &mut Vec<String>,
    values: &mut Vec<SqlValue>,
    expr: &str,
    value: Option<&str>,
) {
    if let Some(text) = value.map(str::trim).filter(|s| !s.is_empty()) {
        let bind = push_param(values, SqlValue::Text(text.to_string()));
        clauses.push(format!("{expr} {bind}"));
    }
}

pub(crate) fn job_progress(j: &Value) -> f64 {
    let total = j["total_items"].as_i64().unwrap_or(0);
    let done = j["processed_items"].as_i64().unwrap_or(0);
    if j["status"] == "completed" && total == 0 {
        1.0
    } else {
        (done as f64 / total.max(1) as f64).clamp(0.0, 1.0)
    }
}

pub(crate) fn collect_json<P: rusqlite::Params>(
    conn: &Connection,
    sql: &str,
    params: P,
    map: impl FnMut(&rusqlite::Row<'_>) -> rusqlite::Result<Value>,
) -> Result<Vec<Value>> {
    let mut stmt = conn.prepare(sql)?;
    let rows = stmt
        .query_map(params, map)?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

pub(crate) fn resolve_alias(conn: &Connection, asset_id: &str) -> Result<String> {
    let sql = "SELECT canonical_asset_id FROM asset_id_aliases WHERE old_asset_id = ?1";
    Ok(conn
        .query_row(sql, [asset_id], |r| r.get(0))
        .optional()?
        .unwrap_or_else(|| asset_id.to_string()))
}

const ASSET_FROM: &str = "FROM logical_assets a";
const VISIBLE_ASSET: &str = "a.is_deleted = 0 AND a.vault_state = 'none'";

// A multi-valued IN before the time key in idx_clock_instant / idx_assets_lib_vault_imp
// forces SQLite to sort the whole scope. Equality scans can instead merge in index order.
fn indexed_catalog_page(
    conn: &Connection,
    sort_key: &str,
    values: &mut Vec<SqlValue>,
    total: i64,
    offset: i64,
    limit: i64,
) -> Result<Option<String>> {
    // Apply the same membership predicate as COUNT, once per unique library (not per asset).
    // Bound the compound statement; unusually large scopes retain the original query.
    const MAX_STREAMS: usize = 16;
    let mut stmt = conn.prepare(&format!(
        "WITH a(origin_library_id) AS (SELECT library_id FROM libraries)
         SELECT origin_library_id FROM a
         WHERE {LIBRARY_SCOPE} AND origin_library_id <> ?1 LIMIT {MAX_STREAMS}"
    ))?;
    let attached = stmt
        .query_map([&values[0]], |r| r.get::<_, SqlValue>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    if attached.len() >= MAX_STREAMS {
        return Ok(None);
    }
    values.extend(attached);
    let streams = (1..=values.len())
        .map(|i| format!(
            "SELECT a.asset_id AS asset_id, {sort_key} AS stamp {ASSET_FROM}
             WHERE {VISIBLE_ASSET} AND a.origin_library_id = ?{i}"
        ))
        .collect::<Vec<_>>()
        .join(" UNION ALL ");

    // Walk from the nearer end. Reverse BOTH keys (including NULL order), then
    // restore descending order during hydration. Clamp the last partial page first.
    let take = limit.min(total - offset);
    let tail = total - offset - take;
    let (dir, skip) = if tail < offset { ("ASC", tail) } else { ("DESC", offset) };
    let take = push_param(values, SqlValue::Integer(take));
    let skip = push_param(values, SqlValue::Integer(skip));
    Ok(Some(format!(
        "{streams} ORDER BY stamp {dir}, asset_id {dir} LIMIT {take} OFFSET {skip}"
    )))
}

// Only when the *assets*, not just the library registry, all belong to this library.
// Two range seeks also reject orphan IDs. MCP's filtered TEMP view must stay on the
// ordinary scoped query (no rowid assumption). Run entirely inside the page snapshot.
fn single_library_count(conn: &Connection, library: &SqlValue) -> Result<Option<i64>> {
    let single: bool = conn.prepare_cached(
        "SELECT NOT EXISTS(SELECT 1 FROM sqlite_temp_master WHERE name='logical_assets')
            AND NOT EXISTS(SELECT 1 FROM logical_assets WHERE origin_library_id < ?1)
            AND NOT EXISTS(SELECT 1 FROM logical_assets WHERE origin_library_id > ?1)"
    )?.query_row([library], |r| r.get(0))?;
    if !single {
        return Ok(None);
    }

    // Avoid counting the much larger hidden range in mostly trashed/vaulted catalogs.
    // This bounded sample selects a plan only: both answers are exact even with rowid gaps.
    let mostly_visible: bool = conn.prepare_cached(&format!(
        "WITH RECURSIVE probe(i) AS (VALUES (0) UNION ALL SELECT i+1 FROM probe WHERE i < 15),
         bounds AS (SELECT (SELECT min(rowid) FROM logical_assets) AS lo,
                           (SELECT max(rowid) FROM logical_assets) AS hi)
         SELECT coalesce(avg((SELECT avg({VISIBLE_ASSET}) FROM
             (SELECT is_deleted, vault_state FROM logical_assets
              WHERE rowid >= lo + (hi-lo)/16*i LIMIT 16) a)) >= 0.6, 0)
         FROM probe, bounds"
    ))?.query_row([], |r| r.get(0))?;
    if !mostly_visible {
        return Ok(None);
    }

    // A bare COUNT(*) lets SQLite count B-tree pages. Subtract disjoint index
    // ranges, not a row-by-row NOT predicate. Both visibility keys are NOT NULL.
    let total = conn.prepare_cached(
        "SELECT (SELECT count(*) FROM logical_assets)
          - (SELECT count(*) FROM logical_assets WHERE origin_library_id=?1 AND is_deleted < 0)
          - (SELECT count(*) FROM logical_assets WHERE origin_library_id=?1 AND is_deleted > 0)
          - (SELECT count(*) FROM logical_assets WHERE origin_library_id=?1 AND is_deleted=0 AND vault_state < 'none')
          - (SELECT count(*) FROM logical_assets WHERE origin_library_id=?1 AND is_deleted=0 AND vault_state > 'none')"
    )?.query_row([library], |r| r.get(0))?;
    Ok(Some(total))
}

fn query_assets_page(
    conn: &Connection,
    from_sql: &str,
    clauses: &[String],
    sort_key: &str,
    mut values: Vec<SqlValue>,
    limit: i64,
    offset: Option<i64>,
) -> Result<(Vec<Value>, i64)> {
    let mut where_sql = format!("{VISIBLE_ASSET} AND {LIBRARY_SCOPE}");
    if !clauses.is_empty() {
        where_sql.push_str(" AND ");
        where_sql.push_str(&clauses.join(" AND "));
    }
    let order_sql = format!("{sort_key} DESC, a.asset_id DESC");
    let count_sql = format!("SELECT COUNT(*) {from_sql} WHERE {where_sql}");
    let catalog = from_sql == ASSET_FROM && clauses.is_empty() && values.len() == 1;
    let fast_count = if catalog && offset.is_some() {
        single_library_count(conn, &values[0])?
    } else {
        None
    };
    let total = match fast_count {
        Some(n) => n,
        None => conn.query_row(&count_sql, params_from_iter(values.iter()), |r| r.get(0))?,
    };
    if offset.unwrap_or(0) >= total {
        return Ok((Vec::new(), total));
    }
    // Selective filters and album joins can have much cheaper access paths.
    let indexed = match offset {
        Some(start) if catalog => {
            indexed_catalog_page(conn, sort_key, &mut values, total, start, limit)?
        }
        _ => None,
    };
    let page_sql = indexed.unwrap_or_else(|| {
        let limit_bind = push_param(&mut values, SqlValue::Integer(limit));
        let offset_sql = offset.map_or_else(String::new, |o| {
            format!(" OFFSET {}", push_param(&mut values, SqlValue::Integer(o)))
        });
        format!("SELECT a.asset_id {from_sql} WHERE {where_sql} ORDER BY {order_sql} LIMIT {limit_bind}{offset_sql}")
    });
    // 延迟回表优化：先仅在 logical_assets 上完成分页切片（不 JOIN file_instances），再只对当前页 <=limit 行聚合文件在线态
    let list_sql = format!(
        "WITH page AS ({page_sql})
         SELECT {ASSET_COLS} FROM page
         JOIN logical_assets a ON a.asset_id = page.asset_id
         {ASSET_JOIN}
         GROUP BY a.asset_id ORDER BY {order_sql}"
    );
    let items = collect_json(conn, &list_sql, params_from_iter(values.iter()), asset_json_from_row)?;
    Ok((items, total))
}

impl Engine {
    pub fn assets_list(&self, p: AssetsListParams) -> Result<Value> {
        self.with_read_conn(|conn| {
            // The scope, count (used for reverse offsets) and rows must see one WAL snapshot.
            let snapshot = conn.unchecked_transaction()?;
            let conn: &Connection = &snapshot;
            ensure_library_conn(conn, &p.library_id)?;
            let limit = p.limit.clamp(1, 1000);
            let offset = p.cursor.as_deref().unwrap_or("0").parse::<i64>().unwrap_or(0).max(0);
            let mut values = vec![SqlValue::Text(p.library_id.clone())];
            let mut clauses = Vec::new();

            push_clause(
                &mut clauses,
                &mut values,
                "a.ai_provenance_kind =",
                p.ai_provenance_kind.as_deref(),
            );
            if p.online_only == Some(true) {
                clauses.push(ONLINE_SQL.to_string());
            }
            let mut from_sql = ASSET_FROM;
            let recent = p.album_id.as_deref() == Some("smart-recent");
            if let Some(album_id) = p.album_id.as_deref().filter(|s| !s.is_empty() && !recent) {
                if album_id == "smart-duplicates" || album_id == "smart-blurry" {
                    let has_fp: i64 = conn
                        .query_row(
                            "SELECT EXISTS(SELECT 1 FROM analysis_media_fingerprints WHERE library_id = ?1 LIMIT 1)",
                            [&p.library_id],
                            |r| r.get(0),
                        )
                        .unwrap_or(0);
                    if has_fp == 1 {
                        from_sql = "FROM analysis_media_fingerprints fp JOIN logical_assets a ON a.asset_id = fp.asset_id";
                        clauses.push(if album_id == "smart-duplicates" {
                            "fp.dup_group_id IS NOT NULL".to_string()
                        } else {
                            "fp.is_blurry = 1".to_string()
                        });
                    } else if let Some((_, _, _, pred)) = SMART_ALBUMS.iter().find(|(id, ..)| *id == album_id) {
                        clauses.push((*pred).to_string());
                    }
                } else if let Some((_, _, _, pred)) = SMART_ALBUMS.iter().find(|(id, ..)| *id == album_id) {
                    clauses.push((*pred).to_string());
                } else {
                    from_sql = "FROM album_assets aa JOIN albums al ON al.album_id = aa.album_id JOIN logical_assets a ON a.asset_id = aa.asset_id";
                    let bind = push_param(&mut values, SqlValue::Text(album_id.to_string()));
                    clauses.push(format!("aa.album_id = {bind}"));
                }
            }

            let sort_key = if recent { "a.imported_at" } else { INSTANT_SQL };
            let (items, total_count) = query_assets_page(
                conn,
                from_sql,
                &clauses,
                sort_key,
                values,
                limit,
                Some(offset),
            )?;
            snapshot.commit()?;
            let next_cursor = (!items.is_empty() && offset + (items.len() as i64) < total_count)
                .then(|| (offset + items.len() as i64).to_string());
            Ok(json!({ "items": items, "next_cursor": next_cursor, "total_count": total_count }))
        })
    }

    pub fn asset_detail(&self, p: AssetsDetailParams) -> Result<Value> {
        let db_path = self.db_path();
        self.with_read_conn(|conn| {
            let asset_id = resolve_alias(conn, &p.asset_id)?;
            let meta: Option<(String, String)> = conn
                .query_row(
                    "SELECT origin_library_id, vault_state FROM logical_assets WHERE asset_id = ?1 AND is_deleted = 0",
                    [&asset_id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            let (origin_lib, vault_state) = meta.ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?;
            if vault_state != "none"
                && !crate::vault_crypto::is_unlocked(&crate::vault_crypto::session_key(&db_path, &origin_lib))
            {
                return Err(anyhow!("VAULT_LOCKED"));
            }
            let asset_sql = format!(
                "SELECT {ASSET_COLS} FROM logical_assets a {ASSET_JOIN}
                 WHERE a.asset_id = ?1 AND a.is_deleted = 0 GROUP BY a.asset_id"
            );
            let asset = conn.query_row(&asset_sql, [&asset_id], asset_json_from_row)
                .optional()?.ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?;

            let files = collect_json(
                conn,
                "SELECT f.file_id, f.rel_path, f.role, f.mime_type, f.byte_size, f.hash_state,
                        f.watch_root_id, r.abs_path, r.is_online
                 FROM file_instances f
                 LEFT JOIN watch_roots r ON r.root_id = f.watch_root_id
                 WHERE f.asset_id = ?1 ORDER BY CASE f.role WHEN 'primary' THEN 0 ELSE 1 END, f.rel_path ASC",
                [&asset_id],
                |r| {
                    let rel: String = r.get(1)?;
                    let root_abs: Option<String> = r.get(7)?;
                    let abs_path = root_abs.as_deref().map(|base| std::path::Path::new(base).join(&rel).to_string_lossy().to_string());
                    Ok(json!({
                        "file_id": r.get::<_, String>(0)?, "rel_path": rel,
                        "role": r.get::<_, String>(2)?, "mime_type": r.get::<_, String>(3)?,
                        "byte_size": r.get::<_, i64>(4)?, "hash_state": r.get::<_, String>(5)?,
                        "root_id": r.get::<_, String>(6)?, "root_abs_path": root_abs,
                        "abs_path": abs_path, "is_online": r.get::<_, Option<i64>>(8)?.unwrap_or(0) != 0
                    }))
                },
            )?;
            let mut signals = collect_json(
                conn,
                "SELECT signal_type, extractor_name, extractor_version, confidence, text_summary, payload_json
                 FROM asset_signals WHERE asset_id = ?1 ORDER BY signal_type ASC, extractor_name ASC",
                [&asset_id],
                |r| {
                    let raw: String = r.get(5)?;
                    Ok(json!({
                        "signal_type": r.get::<_, String>(0)?, "extractor_name": r.get::<_, String>(1)?,
                        "extractor_version": r.get::<_, String>(2)?, "confidence": r.get::<_, Option<f64>>(3)?,
                        "text_summary": r.get::<_, Option<String>>(4)?,
                        "payload_json": serde_json::from_str::<Value>(&raw).unwrap_or_else(|_| json!({}))
                    }))
                },
            )?;
            crate::faces::hydrate_face_signal(conn, &asset_id, &mut signals)?;
            Ok(json!({ "asset": asset, "files": files, "signals": signals }))
        })
    }

    pub fn search(&self, p: SearchQueryParams) -> Result<Value> {
        self.search_with_phase(p, "all")
    }

    /// 支持分阶段异步搜索（`phase = "fast" | "deep" | "all"`），并将 SigLIP2 文本编码移出 DB 锁、查询走只读 WAL 连接。
    pub fn search_with_phase(&self, p: SearchQueryParams, phase_str: &str) -> Result<Value> {
        let phase = crate::search_hybrid::SearchPhase::parse(phase_str);
        let trimmed = p.query.trim().to_string();
        let filters = p.filters.unwrap_or_default();

        if !trimmed.is_empty() {
            // 第一步：在 DB 锁外检查并执行 SigLIP2 文本编码，彻底避免冷启动/推理阻塞后台写事务或其他 RPC
            #[cfg(target_os = "macos")]
            let precomputed_qvec: Option<Vec<f32>> = if matches!(
                phase,
                crate::search_hybrid::SearchPhase::Deep | crate::search_hybrid::SearchPhase::All
            ) && crate::siglip2::text_available()
            {
                let has_vec = self.with_read_conn(|conn| {
                    let exists: i64 = conn
                        .query_row(
                            "SELECT EXISTS(SELECT 1 FROM analysis_semantic_vectors LIMIT 1)",
                            [],
                            |r| r.get(0),
                        )
                        .unwrap_or(0);
                    Ok(exists == 1)
                })?;
                if has_vec {
                    crate::siglip2::embed_text(&trimmed).ok()
                } else {
                    None
                }
            } else {
                None
            };
            #[cfg(not(target_os = "macos"))]
            let precomputed_qvec: Option<Vec<f32>> = None;

            let fts_expr = build_fts_query(&trimmed);
            return self.with_read_conn(|conn| {
                let exists = conn
                    .query_row("SELECT 1 FROM libraries WHERE library_id = ?1", [&p.library_id], |_| Ok(()))
                    .optional()?
                    .is_some();
                if !exists {
                    return Err(anyhow!("LIBRARY_NOT_FOUND"));
                }
                let out = crate::search_hybrid::hybrid_search_phased(
                    conn,
                    &p.library_id,
                    &trimmed,
                    fts_expr.as_deref(),
                    &filters,
                    p.limit,
                    phase,
                    precomputed_qvec.as_deref(),
                )?;
                Ok(json!({
                    "items": out.items,
                    "total_matched": out.total_matched,
                    "search_stage": out.search_stage,
                    "has_more_phases": out.has_more_phases,
                    "query_intent": out.query_intent
                }))
            });
        }

        self.with_read_conn(|conn| {
            let exists = conn
                .query_row("SELECT 1 FROM libraries WHERE library_id = ?1", [&p.library_id], |_| Ok(()))
                .optional()?
                .is_some();
            if !exists {
                return Err(anyhow!("LIBRARY_NOT_FOUND"));
            }
            let mut values = vec![SqlValue::Text(p.library_id)];
            let mut clauses = Vec::new();
            let from_sql = ASSET_FROM;

            push_clause(
                &mut clauses,
                &mut values,
                "a.ai_provenance_kind =",
                filters.ai_provenance_kind.as_deref(),
            );
            push_clause(&mut clauses, &mut values, "a.media_kind =", filters.media_kind.as_deref());
            if let Some(has_ocr) = filters.has_ocr {
                clauses.push(if has_ocr { OCR_SQL.to_string() } else { format!("NOT ({OCR_SQL})") });
            }
            apply_date_bounds(&mut clauses, &mut values, &filters);

            if clauses.is_empty() {
                return Ok(json!({
                    "items": [],
                    "total_matched": 0,
                    "search_stage": "fast",
                    "has_more_phases": false
                }));
            }
            let (items, total_matched) = query_assets_page(
                conn,
                from_sql,
                &clauses,
                INSTANT_SQL,
                values,
                p.limit.clamp(1, 500),
                None,
            )?;
            Ok(json!({
                "items": items,
                "total_matched": total_matched,
                "search_stage": "fast",
                "has_more_phases": false
            }))
        })
    }
}
