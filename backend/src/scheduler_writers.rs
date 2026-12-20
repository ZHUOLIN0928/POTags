use crate::scheduler::upsert_signal;
use anyhow::Result;
use rusqlite::{params, Connection, OptionalExtension, Transaction};
use serde_json::json;
use std::collections::HashMap;

pub(crate) fn mark_cap_status(
    tx: &Transaction<'_>,
    asset_id: &str,
    cap: (&str, &str),
    status: &str,
    now: &str,
) -> Result<()> {
    tx.execute(
        "INSERT OR REPLACE INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
         VALUES(?1, ?2, ?3, ?4, ?5)",
        params![asset_id, cap.0, cap.1, status, now],
    )?;
    Ok(())
}

/// 瞬态失败首次标记 retry_pending 以便下次自动重试，二次仍失败再落为 failed 避免死循环。
pub(crate) fn mark_cap_transient_or_failed(
    tx: &Transaction<'_>,
    asset_id: &str,
    cap: (&str, &str),
    now: &str,
) -> Result<bool> {
    let prev: Option<String> = tx
        .query_row(
            "SELECT status FROM analysis_capability_state
             WHERE asset_id = ?1 AND capability = ?2 AND model_version = ?3 LIMIT 1",
            params![asset_id, cap.0, cap.1],
            |r| r.get(0),
        )
        .optional()?;
    let next_status = if prev.as_deref() == Some("retry_pending") {
        "failed"
    } else {
        "retry_pending"
    };
    mark_cap_status(tx, asset_id, cap, next_status, now)?;
    Ok(next_status == "failed")
}

/// 确保资产在 `fts_asset_search` 中拥有正确分词的文件名与地点基线记录（避免中文文件名直接落原串导致无法子串命中）。
pub(crate) fn ensure_fts_row(tx: &Transaction<'_>, asset_id: &str) -> Result<()> {
    if crate::db::fts_rowid_for(tx, asset_id)?.is_some() {
        return Ok(());
    }
    if let Some(existing_rid) = tx
        .query_row("SELECT rowid FROM fts_asset_search WHERE asset_id = ?1 LIMIT 1", [asset_id], |r| r.get::<_, i64>(0))
        .optional()?
    {
        crate::db::fts_upsert_rowid(tx, asset_id, existing_rid)?;
        return Ok(());
    }
    let row: Option<(String, String)> = tx
        .query_row(
            "SELECT primary_filename, coalesce(location_label, '')
             FROM logical_assets WHERE asset_id = ?1 AND vault_state = 'none' AND is_deleted = 0",
            [asset_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    if let Some((fname, loc)) = row {
        tx.execute(
            "INSERT INTO fts_asset_search(asset_id, primary_filename, location_label, ocr_text, ai_provenance_text, tags_text)
             VALUES(?1, ?2, ?3, '', '', '')",
            params![asset_id, crate::text_index::tokenize(&fname), crate::text_index::tokenize(&loc)],
        )?;
        crate::db::fts_upsert_rowid(tx, asset_id, tx.last_insert_rowid())?;
    }
    Ok(())
}

pub(crate) fn write_ocr(
    tx: &Transaction<'_>,
    asset_id: &str,
    text: &[crate::vision_ocr::RecognizedText],
    now: &str,
) -> Result<()> {
    tx.execute(
        "DELETE FROM asset_signals WHERE asset_id = ?1 AND extractor_name = 'apple_vision' AND signal_type = 'ocr_text'",
        [asset_id],
    )?;
    if !text.is_empty() {
        let summary = text.iter().map(|i| i.text.as_str()).collect::<Vec<_>>().join(" ");
        let conf = text.iter().map(|i| i.confidence).sum::<f32>() / text.len() as f32;
        let lines: Vec<_> = text
            .iter()
            .map(|l| json!({"text": l.text, "confidence": l.confidence, "box": {"x": l.x, "y": l.y, "width": l.width, "height": l.height}}))
            .collect();
        let payload = json!({"extractor": "apple_vision", "revision": "system", "lines": lines});
        upsert_signal(tx, &format!("signal-{asset_id}-ocr"), asset_id, "ocr_text", "apple_vision", "1", Some(conf), Some(&summary), &payload.to_string(), now)?;
        crate::db::fts_update_column(tx, asset_id, "ocr_text", &crate::text_index::tokenize(&summary))?;
    } else {
        crate::db::fts_update_column(tx, asset_id, "ocr_text", "")?;
    }
    Ok(())
}

pub(crate) fn vision_faces_match(
    face: &crate::onnx_analysis::FaceEmbedding,
    vision_faces: &[crate::vision_ocr::DetectedFace],
) -> bool {
    let fa = face.width * face.height;
    if fa <= 0.0 {
        return false;
    }
    vision_faces.iter().filter(|vf| vf.confidence >= 0.45).any(|vf| {
        let va = vf.width * vf.height;
        if va <= 0.0 {
            return false;
        }
        let iw = ((face.x + face.width).min(vf.x + vf.width) - face.x.max(vf.x)).max(0.0);
        let ih = ((face.y + face.height).min(vf.y + vf.height) - face.y.max(vf.y)).max(0.0);
        let inter = iw * ih;
        let union = fa + va - inter;
        (union > 0.0 && inter / union >= 0.10) || (inter / fa.min(va) >= 0.20)
    })
}

pub(crate) fn write_faces(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    vision_faces: &[crate::vision_ocr::DetectedFace],
    embeddings: Option<&[crate::onnx_analysis::FaceEmbedding]>,
    face_models: &mut Option<Vec<crate::face_model::IdentityModel>>,
    now: &str,
) -> Result<()> {
    let (ext, count, conf, payload) = if let Some(embs) = embeddings {
        let _ = tx.execute(
            "DELETE FROM asset_signals WHERE asset_id = ?1 AND signal_type = 'face_summary' AND extractor_name = 'apple_vision'",
            [asset_id],
        );
        let avg = if embs.is_empty() { 0.0 } else { embs.iter().map(|f| f.confidence).sum::<f32>() / embs.len() as f32 };
        let ids = if embs.is_empty() {
            Vec::new()
        } else {
            if face_models.is_none() {
                *face_models = Some(crate::face_model::load_candidate_models(tx, library_id, "", -1)?);
            }
            crate::faces::assign_face_identities_with_cache(
                tx,
                library_id,
                asset_id,
                embs,
                0,
                face_models.as_mut().expect("face_models initialized"),
            )?
        };
        let items = embs.iter().zip(ids.iter()).enumerate().map(|(i, (f, id))| {
            let name = tx.query_row("SELECT display_name FROM analysis_face_identities WHERE identity_id = ?1", [id], |r| r.get::<_, Option<String>>(0))?;
            Ok(json!({
                "ordinal": i, "confidence": f.confidence, "quality": (f.quality_score * 1000.0).round() / 1000.0,
                "identity_id": id, "display_name": name,
                "box": {"x": f.x, "y": f.y, "width": f.width, "height": f.height},
                "embedding_model": "sface"
            }))
        }).collect::<Result<Vec<_>>>()?;
        ("yunet_sface", embs.len(), avg, json!({"extractor": "yunet_sface", "embedding_model": "opencv_zoo_sface_2021dec", "faces": items}))
    } else {
        let avg = if vision_faces.is_empty() { 0.0 } else { vision_faces.iter().map(|f| f.confidence).sum::<f32>() / vision_faces.len() as f32 };
        let items: Vec<_> = vision_faces.iter().map(|f| json!({"confidence": f.confidence, "box": {"x": f.x, "y": f.y, "width": f.width, "height": f.height}})).collect();
        ("apple_vision", vision_faces.len(), avg, json!({"extractor": "apple_vision_face_rectangles", "faces": items}))
    };
    upsert_signal(tx, &format!("signal-{asset_id}-faces"), asset_id, "face_summary", ext, "1", Some(conf), Some(&format!("检测到 {count} 张人脸")), &payload.to_string(), now)
}

pub(crate) fn write_provenance(
    tx: &Transaction<'_>,
    asset_id: &str,
    generator: Option<&'static str>,
    c2pa: Option<&crate::provenance::C2paVerification>,
    errors: &[String],
    now: &str,
) -> Result<()> {
    let mut signed_ai = None;
    if let Some(c2pa) = c2pa {
        if c2pa.has_manifest {
            let state = c2pa.validation_state.as_deref().unwrap_or("invalid");
            upsert_signal(tx, &format!("signal-{asset_id}-c2pa"), asset_id, "c2pa_manifest", "c2pa-rs", "0.92", Some(1.0), Some(&format!("C2PA 验签状态: {state}")), &serde_json::to_string(c2pa)?, now)?;
            crate::db::fts_append_provenance(tx, asset_id, &format!("C2PA {state}"))?;
            if matches!(state, "valid" | "trusted") {
                tx.execute("UPDATE logical_assets SET ai_provenance_kind = 'c2pa_verified', updated_at = ?1 WHERE asset_id = ?2 AND ai_provenance_kind != 'ai_generated'", params![now, asset_id])?;
            }
        }
        signed_ai = c2pa.digital_sources.iter().find_map(|s| crate::metadata::generator(s)).filter(|_| matches!(c2pa.validation_state.as_deref(), Some("valid" | "trusted")));
    }
    let label = generator.or(signed_ai);
    if let Some(label) = label {
        tx.execute("UPDATE logical_assets SET ai_provenance_kind = 'ai_generated', updated_at = ?1 WHERE asset_id = ?2", params![now, asset_id])?;
        crate::db::fts_append_provenance(tx, asset_id, &crate::text_index::tokenize(label))?;
    }
    upsert_signal(tx, &format!("analysis-{asset_id}"), asset_id, "ai_provenance", "potags-analysis-v2", "2", None, label, &json!({"generator": label, "errors": errors}).to_string(), now)
}

pub(crate) fn par_map<T: Send, R: Send>(
    items: Vec<T>,
    workers: usize,
    f: impl Fn(T) -> R + Sync,
) -> Vec<R> {
    if workers <= 1 || items.len() <= 1 {
        return items.into_iter().map(f).collect();
    }
    let chunk_len = items.len().div_ceil(workers);
    let mut chunks: Vec<Vec<T>> = Vec::with_capacity(workers);
    let mut iter = items.into_iter();
    loop {
        let chunk: Vec<T> = iter.by_ref().take(chunk_len).collect();
        if chunk.is_empty() {
            break;
        }
        chunks.push(chunk);
    }
    std::thread::scope(|scope| {
        let handles: Vec<_> = chunks
            .into_iter()
            .map(|chunk| scope.spawn(|| chunk.into_iter().map(&f).collect::<Vec<_>>()))
            .collect();
        handles.into_iter().flat_map(|h| h.join().unwrap_or_default()).collect()
    })
}

pub(crate) fn load_done_caps(conn: &Connection, asset_id: &str) -> Result<HashMap<String, String>> {
    let mut stmt = conn.prepare(
        "SELECT capability, model_version FROM analysis_capability_state
         WHERE asset_id = ?1 AND status IN ('done', 'failed')",
    )?;
    let map = stmt
        .query_map([asset_id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?
        .collect::<rusqlite::Result<HashMap<_, _>>>()?;
    Ok(map)
}
