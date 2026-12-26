use crate::{scheduler::upsert_signal, text_index::tokenize};
use anyhow::Result;
use rusqlite::{params, Connection, OptionalExtension, Transaction};
use serde_json::{json, Value};
use std::{collections::HashSet, sync::RwLock};

pub use crate::tag_lexicon::{
    bilingual_summary_from_labels, coco_zh_aliases, AutoTagHit, CAP_AUTO_TAGS, ZERO_SHOT_LEXICON,
};

#[cfg(target_os = "macos")]
use crate::siglip2;

#[cfg(target_os = "macos")]
pub type LexiconEntry = (String, String, String, Vec<f32>);

#[cfg(target_os = "macos")]
static LEXICON_CACHE: RwLock<Option<Vec<LexiconEntry>>> = RwLock::new(None);

#[cfg(target_os = "macos")]
pub fn clear_lexicon_cache() {
    if let Ok(mut guard) = LEXICON_CACHE.write() {
        *guard = None;
    }
}

/// 写入 YOLOX 双语物体检测信号并刷新统一 tags_text 索引。
#[cfg(target_os = "macos")]
pub fn write_bilingual_objects(
    tx: &Transaction<'_>,
    asset_id: &str,
    detections: &[crate::onnx_analysis::ObjectDetection],
    now: &str,
) -> Result<()> {
    let labels: Vec<&str> = detections.iter().map(|d| d.label.as_str()).collect();
    let summary = bilingual_summary_from_labels(&labels);
    let conf = detections.iter().map(|d| d.confidence).fold(0.0f32, f32::max);
    let items: Vec<Value> = detections
        .iter()
        .map(|d| {
            let (zh, _) = coco_zh_aliases(&d.label);
            json!({
                "label": d.label, "label_zh": zh, "confidence": d.confidence,
                "box": {"x": d.x, "y": d.y, "width": d.width, "height": d.height}
            })
        })
        .collect();
    let payload = json!({
        "model": "opencv_zoo_yolox_s_2022nov",
        "accelerator": "coreml_with_cpu_fallback",
        "detections": items
    });
    upsert_signal(
        tx, &format!("signal-{asset_id}-objects"), asset_id, "exif_extended",
        "opencv_zoo_yolox_s", "2022nov", Some(conf), Some(&summary), &payload.to_string(), now,
    )?;
    rebuild_asset_tags_fts(tx, asset_id)
}

#[cfg(target_os = "macos")]
impl crate::Engine {
    /// 无锁构建并持久化零样本中文词库向量（进程内 RwLock + SQLite 双级缓存，命中内存缓存时零 SQL 读取）。
    pub(crate) fn load_or_build_lexicon(&self) -> Vec<LexiconEntry> {
        if let Some(cached) = LEXICON_CACHE
            .read()
            .ok()
            .and_then(|g| g.clone())
            .filter(|v| v.len() == ZERO_SHOT_LEXICON.len())
        {
            return cached;
        }
        let mut existing = self.with_read_conn(load_lexicon_rows).unwrap_or_default();
        if existing.len() == ZERO_SHOT_LEXICON.len() {
            if let Ok(mut guard) = LEXICON_CACHE.write() {
                *guard = Some(existing.clone());
            }
            return existing;
        }
        if !siglip2::text_available() {
            return existing;
        }
        let existing_keys: HashSet<String> = existing.iter().map(|r| r.0.clone()).collect();
        let mut newly_encoded = Vec::new();
        for &(key, label_zh, category, prompt) in ZERO_SHOT_LEXICON {
            if existing_keys.contains(key) {
                continue;
            }
            if let Ok(vec) = siglip2::embed_text(prompt) {
                newly_encoded.push((key.to_string(), label_zh.to_string(), category.to_string(), vec));
            }
        }
        if !newly_encoded.is_empty() {
            persist_lexicon_batch(self, &newly_encoded);
            existing.extend(newly_encoded);
        }
        if existing.len() == ZERO_SHOT_LEXICON.len() {
            if let Ok(mut guard) = LEXICON_CACHE.write() {
                *guard = Some(existing.clone());
            }
        }
        existing
    }
}

#[cfg(target_os = "macos")]
fn persist_lexicon_batch(engine: &crate::Engine, entries: &[LexiconEntry]) {
    let mut db = engine.db_lock();
    let Ok(tx) = db.tx() else { return };
    let now = crate::db::Database::now();
    for (key, label_zh, category, vec) in entries {
        let blob = siglip2::encode_f32_blob(vec);
        let _ = tx.execute(
            "INSERT OR REPLACE INTO analysis_tag_lexicon(
                tag_key, label_zh, category, model_name, vector_blob, updated_at
             ) VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
            params![key, label_zh, category, siglip2::SIGLIP2_MODEL_NAME, blob, now],
        );
    }
    let _ = tx.commit();
}

#[cfg(target_os = "macos")]
pub fn load_lexicon_rows(conn: &Connection) -> Result<Vec<LexiconEntry>> {
    let mut stmt = conn.prepare(
        "SELECT tag_key, label_zh, category, vector_blob
         FROM analysis_tag_lexicon WHERE model_name = ?1",
    )?;
    let rows = stmt
        .query_map([siglip2::SIGLIP2_MODEL_NAME], |r| {
            let blob: Vec<u8> = r.get(3)?;
            Ok((r.get(0)?, r.get(1)?, r.get(2)?, siglip2::decode_f32_blob(&blob)))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

/// 优先使用传入向量，若无则从 `analysis_semantic_vectors` 回填并持久化零样本+个人原型标签。
#[cfg(target_os = "macos")]
pub fn backfill_or_infer_auto_tags(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    fresh_vec: Option<&[f32]>,
    nsfw_prob: Option<f32>,
    lexicon: &[LexiconEntry],
    now: &str,
) -> Result<()> {
    let stored = if fresh_vec.is_some() {
        None
    } else {
        tx.query_row(
            "SELECT vector_blob FROM analysis_semantic_vectors WHERE asset_id = ?1 AND model_name = ?2",
            params![asset_id, siglip2::SIGLIP2_MODEL_NAME],
            |r| r.get::<_, Vec<u8>>(0),
        )
        .optional()?
        .map(|b| siglip2::decode_f32_blob(&b))
    };
    let ocr_text: String = tx
        .query_row(
            "SELECT COALESCE(text_summary, '') FROM asset_signals WHERE asset_id = ?1 AND signal_type = 'ocr_text' LIMIT 1",
            [asset_id],
            |r| r.get(0),
        )
        .unwrap_or_default();
    if let Some(vec) = fresh_vec.or(stored.as_deref()) {
        let hits = infer_and_persist_auto_tags(tx, library_id, asset_id, vec, lexicon, now)?;
        let tag_names: Vec<String> = hits.into_iter().map(|h| h.tag).collect();
        let report = crate::privacy_guard::evaluate_privacy_with_nsfw(&ocr_text, &tag_names, nsfw_prob);
        crate::privacy_guard::persist_privacy_report(tx, asset_id, &report, now)?;
    } else {
        tx.execute(
            "INSERT OR REPLACE INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
             VALUES(?1, ?2, ?3, 'done', ?4)",
            params![asset_id, CAP_AUTO_TAGS.0, CAP_AUTO_TAGS.1, now],
        )?;
        let report = crate::privacy_guard::evaluate_privacy_with_nsfw(&ocr_text, &[], nsfw_prob);
        crate::privacy_guard::persist_privacy_report(tx, asset_id, &report, now)?;
    }
    Ok(())
}

/// 复用已算好的 768 维 SigLIP2 向量，毫秒级计算零样本中文标签 + 个人原型标签（自动排除用户已否决标签）。
#[cfg(target_os = "macos")]
pub fn infer_and_persist_auto_tags(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    embedding: &[f32],
    lexicon: &[LexiconEntry],
    now: &str,
) -> Result<Vec<AutoTagHit>> {
    let rejected = crate::personal_concepts::load_rejected_tags(tx, asset_id)?;
    let mut hits: Vec<AutoTagHit> = Vec::new();
    for hit in crate::personal_search::score_personal_concepts(tx, library_id, embedding)? {
        if !rejected.contains(&hit.tag) {
            hits.push(hit);
        }
    }
    // SigLIP2 图文余弦在 0.05~0.16 区间：用相对中位数分离度 + 绝对底噪双门限筛选高置信中文标签
    let mut all_scored: Vec<(&str, &str, f32)> = lexicon
        .iter()
        .filter(|(_, zh, _, _)| !rejected.contains(zh))
        .map(|(_, zh, cat, vec)| (zh.as_str(), cat.as_str(), siglip2::dot_product(embedding, vec)))
        .collect();
    all_scored.sort_by(|a, b| b.2.total_cmp(&a.2));
    if let Some(&(_, _, top_score)) = all_scored.first() {
        let median = all_scored[all_scored.len() / 2].2;
        let floor = (top_score - 0.018).max(median + 0.030).max(0.074);
        for (zh, cat, score) in all_scored.into_iter().take(4) {
            let min_score = if matches!(zh, "代码界面" | "二维码") { floor.max(0.090) } else { floor };
            if score >= min_score && !hits.iter().any(|h| h.tag == zh) {
                hits.push(AutoTagHit {
                    tag: zh.to_string(),
                    category: cat.to_string(),
                    score,
                    source: "siglip2_zeroshot",
                });
            }
        }
    }
    hits.truncate(6);

    let summary = hits.iter().map(|h| h.tag.as_str()).collect::<Vec<_>>().join(" ");
    let top_conf = hits.first().map(|h| h.score).unwrap_or(0.0);
    let tags_json: Vec<Value> = hits
        .iter()
        .map(|h| {
            json!({
                "tag": h.tag, "category": h.category,
                "score": (h.score * 1000.0).round() / 1000.0, "source": h.source
            })
        })
        .collect();
    let payload = json!({
        "model": siglip2::SIGLIP2_MODEL_NAME,
        "lexicon_version": CAP_AUTO_TAGS.1,
        "tags": tags_json
    });
    upsert_signal(
        tx, &format!("signal-{asset_id}-auto-tags"), asset_id, "exif_extended",
        "potags_auto_tags", "1", Some(top_conf), Some(&summary), &payload.to_string(), now,
    )?;
    tx.execute(
        "INSERT OR REPLACE INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
         VALUES(?1, ?2, ?3, 'done', ?4)",
        params![asset_id, CAP_AUTO_TAGS.0, CAP_AUTO_TAGS.1, now],
    )?;
    rebuild_asset_tags_fts(tx, asset_id)?;
    Ok(hits)
}

/// 统一重建单条资产的 `fts_asset_search.tags_text`（聚合双语物体 + 自动场景标签 + 人物姓名 + 相机/拍摄年月 + 用户正标签/备注；私密/删除资产自动移出 FTS5）。
pub fn rebuild_asset_tags_fts(conn: &Connection, asset_id: &str) -> Result<()> {
    let meta: Option<(String, String, String, String, String, String, i64, String)> = conn
        .query_row(
            "SELECT primary_filename, coalesce(location_label, ''), coalesce(camera_make, ''),
                    coalesce(camera_model, ''), coalesce(lens_model, ''), coalesce(captured_at, ''),
                    is_deleted, vault_state
             FROM logical_assets WHERE asset_id = ?1",
            [asset_id],
            |r| {
                Ok((
                    r.get(0)?,
                    r.get(1)?,
                    r.get(2)?,
                    r.get(3)?,
                    r.get(4)?,
                    r.get(5)?,
                    r.get(6)?,
                    r.get(7)?,
                ))
            },
        )
        .ok();
    let Some((fname, loc, make, model, lens, captured_at, is_deleted, vault_state)) = meta else {
        return Ok(());
    };
    if is_deleted != 0 || vault_state != "none" {
        let _ = crate::db::fts_delete_asset(conn, asset_id);
        return Ok(());
    }

    let mut parts: Vec<String> = Vec::new();
    // 剔除噪音模板信号（face_summary 的“检测到 N 张人脸”），保留 potags_privacy_guard 干净的证件/票据类型摘要（如“身份证/发票/车票机票”）进 FTS5 秒搜
    let mut stmt = conn.prepare(
        "SELECT text_summary FROM asset_signals
         WHERE asset_id = ?1
           AND signal_type NOT IN ('ocr_text', 'ai_provenance', 'c2pa_manifest', 'semantic_embedding', 'quality_score', 'phash', 'face_summary')
           AND text_summary IS NOT NULL AND trim(text_summary) != ''",
    )?;
    for summary in stmt
        .query_map([asset_id], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?
    {
        let cleaned = summary
            .split(" · ")
            .filter(|seg| !seg.starts_with("视频 ") && !seg.ends_with("关键段"))
            .collect::<Vec<_>>()
            .join(" ");
        if !cleaned.trim().is_empty() {
            parts.push(cleaned);
        }
    }

    // 纳入已命名人物姓名，支持搜索人名直接毫秒级命中
    if let Ok(mut pstmt) = conn.prepare(
        "SELECT DISTINCT i.display_name
         FROM analysis_face_observations o
         JOIN analysis_face_identities i ON i.identity_id = o.identity_id
         WHERE o.asset_id = ?1 AND i.display_name IS NOT NULL AND trim(i.display_name) != ''",
    ) {
        if let Ok(rows) = pstmt.query_map([asset_id], |r| r.get::<_, String>(0)) {
            parts.extend(rows.flatten());
        }
    }

    // 纳入相机品牌/型号/镜头与拍摄年份年月
    for field in [&make, &model, &lens] {
        if !field.trim().is_empty() {
            parts.push(field.trim().to_string());
        }
    }
    if captured_at.len() >= 7 {
        parts.push(captured_at[..4].to_string());
        parts.push(captured_at[..7].to_string());
    }

    let mut ustmt = conn.prepare(
        "SELECT tag, note FROM analysis_user_tags WHERE asset_id = ?1 AND polarity > 0",
    )?;
    let mut urows = ustmt.query([asset_id])?;
    while let Some(row) = urows.next()? {
        let (tag, note): (String, String) = (row.get(0)?, row.get(1)?);
        if !tag.is_empty() && tag != "__note__" {
            parts.push(tag);
        }
        if !note.is_empty() {
            parts.push(note);
        }
    }
    let indexed = tokenize(&parts.join(" "));
    if crate::db::fts_update_column(conn, asset_id, "tags_text", &indexed)? == 0 {
        conn.execute(
            "INSERT INTO fts_asset_search(asset_id, primary_filename, location_label, ocr_text, ai_provenance_text, tags_text)
             VALUES(?1, ?2, ?3, '', '', ?4)",
            params![asset_id, tokenize(&fname), tokenize(&loc), indexed],
        )?;
        crate::db::fts_upsert_rowid(conn, asset_id, conn.last_insert_rowid())?;
    }
    Ok(())
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;

    #[test]
    fn lexicon_cache_hit_skips_sqlite_read() {
        let dir = tempfile::tempdir().unwrap();
        let engine = crate::Engine::open(dir.path().join("lex.sqlite")).unwrap();
        let fake_lexicon: Vec<LexiconEntry> = ZERO_SHOT_LEXICON
            .iter()
            .map(|&(k, zh, cat, _)| (k.to_string(), zh.to_string(), cat.to_string(), vec![0.1f32; 4]))
            .collect();
        {
            let mut guard = LEXICON_CACHE.write().unwrap();
            *guard = Some(fake_lexicon.clone());
        }
        // Drop the table to prove load_or_build_lexicon does not query SQLite when LEXICON_CACHE is warm.
        engine.db_lock().conn.execute("DROP TABLE analysis_tag_lexicon", []).unwrap();
        let loaded = engine.load_or_build_lexicon();
        assert_eq!(loaded.len(), ZERO_SHOT_LEXICON.len());
        assert_eq!(loaded[0].0, fake_lexicon[0].0);
        clear_lexicon_cache();
    }
}
