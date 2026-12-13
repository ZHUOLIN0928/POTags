use crate::{
    db::Database,
    media_quality,
    scheduler::{advance_job, complete_job_if_empty, upsert_signal},
    semantic_tags::{self, CAP_AUTO_TAGS},
    siglip2, Engine,
};
use anyhow::Result;
use rusqlite::{params, Connection, Transaction};
use serde_json::json;
use std::collections::HashMap;

const CAP_CORE: (&str, &str) = ("core_vision", "v2");
const CAP_QUALITY: (&str, &str) = ("quality_dedup", "v2");
const CAP_YOLOX: (&str, &str) = ("yolox", "2022nov");
const CAP_FACES: (&str, &str) = ("faces_sface", "yunet_sface_v1");
const CAP_SIGLIP2: (&str, &str) = ("siglip2", siglip2::SIGLIP2_MODEL_NAME);

fn active_capabilities() -> Vec<(&'static str, &'static str)> {
    let mut caps = vec![CAP_CORE, CAP_QUALITY, crate::privacy_guard::CAP_PRIVACY_GUARD];
    if crate::onnx_analysis::yolo_available() {
        caps.push(CAP_YOLOX);
    }
    if crate::onnx_analysis::faces_available() {
        caps.push(CAP_FACES);
    }
    if siglip2::vision_available() {
        caps.push(CAP_SIGLIP2);
        if siglip2::text_available() {
            caps.push(CAP_AUTO_TAGS);
        }
    }
    caps
}

fn missing_cap_predicate() -> String {
    let clauses: Vec<String> = active_capabilities()
        .into_iter()
        .map(|(cap, ver)| {
            format!(
                "NOT EXISTS (SELECT 1 FROM analysis_capability_state c
                             WHERE c.asset_id = f.asset_id AND c.capability = '{cap}'
                               AND c.model_version = '{ver}' AND c.status IN ('done', 'failed'))"
            )
        })
        .collect();
    format!("({})", clauses.join(" OR "))
}

pub(crate) fn complete_analysis_jobs_if_empty(
    conn: &Connection,
    library_id: &str,
    now: &str,
) -> Result<()> {
    if !crate::scheduler::can_complete_library_jobs(conn, library_id)? {
        return Ok(());
    }
    let missing = missing_cap_predicate();
    let pending = format!(
        "SELECT 1 FROM file_instances f
         JOIN watch_roots r ON r.root_id = f.watch_root_id
         JOIN logical_assets a ON a.asset_id = f.asset_id
         WHERE r.library_id = ?2 AND r.is_online = 1 AND f.role = 'primary'
           AND f.hash_state IN ('pending', 'verified')
           AND a.vault_state = 'none' AND a.is_deleted = 0
           AND ((a.media_kind != 'video' AND {missing})
                OR (a.media_kind = 'video' AND NOT EXISTS (
                    SELECT 1 FROM analysis_capability_state c
                    WHERE c.asset_id = f.asset_id
                      AND c.capability = '{vcap}' AND c.model_version = '{vver}'
                      AND c.status IN ('done', 'failed')
                )))",
        vcap = crate::video_analysis::CAP_VIDEO_TIMELINE.0,
        vver = crate::video_analysis::CAP_VIDEO_TIMELINE.1,
    );
    for kind in ["ocr_extract", "ai_provenance"] {
        complete_job_if_empty(conn, library_id, kind, &pending, now)?;
    }
    if siglip2::vision_available() {
        let sem_pending = format!(
            "SELECT 1 FROM file_instances f
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             JOIN logical_assets a ON a.asset_id = f.asset_id
             WHERE r.library_id = ?2 AND r.is_online = 1 AND f.role = 'primary'
               AND f.hash_state IN ('pending', 'verified')
               AND a.vault_state = 'none' AND a.is_deleted = 0
               AND ((a.media_kind != 'video' AND NOT EXISTS (
                        SELECT 1 FROM analysis_capability_state c
                        WHERE c.asset_id = f.asset_id AND c.capability = '{scap}'
                          AND c.model_version = '{sver}' AND c.status IN ('done', 'failed')
                    ))
                    OR (a.media_kind = 'video' AND NOT EXISTS (
                        SELECT 1 FROM analysis_capability_state c
                        WHERE c.asset_id = f.asset_id AND c.capability = '{vcap}'
                          AND c.model_version = '{vver}' AND c.status IN ('done', 'failed')
                    )))",
            scap = CAP_SIGLIP2.0,
            sver = CAP_SIGLIP2.1,
            vcap = crate::video_analysis::CAP_VIDEO_TIMELINE.0,
            vver = crate::video_analysis::CAP_VIDEO_TIMELINE.1,
        );
        complete_job_if_empty(conn, library_id, "semantic_embed", &sem_pending, now)?;
    }
    Ok(())
}

impl Engine {
    pub(crate) fn run_image_analysis_batch(&self, library_id: &str, max: usize) -> Result<usize> {
        let missing = missing_cap_predicate();
        let sql = format!(
            "SELECT f.asset_id, r.abs_path, f.rel_path FROM file_instances f
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             JOIN logical_assets a ON a.asset_id = f.asset_id
             WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
               AND f.hash_state = 'verified' AND a.media_kind != 'video'
               AND a.vault_state = 'none' AND a.is_deleted = 0
               AND {missing}
             ORDER BY f.created_at LIMIT ?2"
        );
        let pending = crate::scheduler::pending_asset_paths(
            &self.db.lock().unwrap().conn,
            &sql,
            library_id,
            max,
        )?;
        let lexicon = if !pending.is_empty() && siglip2::text_available() {
            self.load_or_build_lexicon()
        } else {
            Vec::new()
        };
        let mut processed = 0;

        for (asset_id, path) in pending {
            let done_caps = load_done_caps(&self.db.lock().unwrap().conn, &asset_id)?;
            let need_core = done_caps.get(CAP_CORE.0).map(String::as_str) != Some(CAP_CORE.1);
            let need_quality =
                done_caps.get(CAP_QUALITY.0).map(String::as_str) != Some(CAP_QUALITY.1);
            let need_yolo = crate::onnx_analysis::yolo_available()
                && done_caps.get(CAP_YOLOX.0).map(String::as_str) != Some(CAP_YOLOX.1);
            let need_faces = crate::onnx_analysis::faces_available()
                && done_caps.get(CAP_FACES.0).map(String::as_str) != Some(CAP_FACES.1);
            let need_siglip = siglip2::vision_available()
                && done_caps.get(CAP_SIGLIP2.0).map(String::as_str) != Some(CAP_SIGLIP2.1);
            let need_privacy = done_caps.get(crate::privacy_guard::CAP_PRIVACY_GUARD.0).map(String::as_str)
                != Some(crate::privacy_guard::CAP_PRIVACY_GUARD.1);
            let need_auto_tags = need_privacy
                || (!lexicon.is_empty()
                    && done_caps.get(CAP_AUTO_TAGS.0).map(String::as_str) != Some(CAP_AUTO_TAGS.1));

            let mut errors: Vec<String> = Vec::new();
            let vision = if need_core || need_quality || need_faces {
                match crate::vision_ocr::analyze(&path) {
                    Ok(v) => Some(v),
                    Err(e) => {
                        errors.push(format!("{e:#}"));
                        None
                    }
                }
            } else {
                None
            };

            let preview = if need_quality || need_yolo || need_faces || need_siglip || need_privacy {
                match crate::pixels::preview(&path) {
                    Ok(img) => Some(img),
                    Err(e) => {
                        errors.push(format!("{e:#}"));
                        None
                    }
                }
            } else {
                None
            };
            let nsfw_prob = if need_privacy {
                preview
                    .as_ref()
                    .and_then(|img| crate::onnx_nsfw::classify_nsfw_probability(img).ok().flatten())
            } else {
                None
            };

            let objects = if need_yolo {
                preview
                    .as_ref()
                    .and_then(|img| crate::onnx_analysis::detect_objects(img).map_err(|e| errors.push(e.to_string())).ok())
            } else {
                None
            };

            let vision_faces = vision.as_ref().map(|v| v.faces.as_slice()).unwrap_or_default();
            let run_sface = need_faces && (vision.is_none() || vision_faces.iter().any(|f| f.confidence >= 0.75));
            let embeddings = if run_sface {
                preview.as_ref().and_then(|img| {
                    crate::onnx_analysis::detect_faces_and_embed(&path, img)
                        .map_err(|e| errors.push(e.to_string()))
                        .ok()
                        .filter(|v| !v.is_empty())
                })
            } else {
                None
            };

            let fingerprint = if need_quality {
                preview
                    .as_ref()
                    .map(|img| media_quality::compute_fingerprint(img, vision.as_ref().and_then(|v| v.aesthetics)))
            } else {
                None
            };

            let semantic_vec = if need_siglip {
                preview
                    .as_ref()
                    .and_then(|img| siglip2::embed_image(img).map_err(|e| errors.push(e.to_string())).ok())
            } else {
                None
            };

            let (generator, c2pa) = if need_core {
                let gen = crate::metadata::detect(&path).unwrap_or_else(|e| {
                    errors.push(e.to_string());
                    None
                });
                let c2pa = crate::provenance::verify_c2pa(&path).unwrap_or_else(|e| {
                    errors.push(e.to_string());
                    Default::default()
                });
                (gen, Some(c2pa))
            } else {
                (None, None)
            };

            let mut db = self.db.lock().unwrap();
            let tx = db.tx()?;
            let now = Database::now();
            tx.execute(
                "INSERT INTO fts_asset_search(asset_id, primary_filename, location_label, ocr_text, ai_provenance_text, tags_text)
                 SELECT asset_id, primary_filename, coalesce(location_label, ''), '', '', '' FROM logical_assets a
                 WHERE asset_id = ?1 AND NOT EXISTS (SELECT 1 FROM fts_asset_search f WHERE f.asset_id = a.asset_id)",
                [&asset_id],
            )?;

            if need_core {
                let text = vision.as_ref().map(|v| v.text.as_slice()).unwrap_or_default();
                write_ocr(&tx, &asset_id, text, &now)?;
                write_provenance(&tx, &asset_id, generator, c2pa.as_ref(), &errors, &now)?;
                mark_cap_status(&tx, &asset_id, CAP_CORE, if vision.is_some() { "done" } else { "failed" }, &now)?;
                advance_job(&tx, library_id, "ocr_extract", vision.is_none(), &now)?;
                advance_job(&tx, library_id, "ai_provenance", !errors.is_empty(), &now)?;
            }
            if need_yolo {
                if let Some(ref objs) = objects {
                    semantic_tags::write_bilingual_objects(&tx, &asset_id, objs, &now)?;
                    mark_cap_status(&tx, &asset_id, CAP_YOLOX, "done", &now)?;
                } else {
                    mark_cap_status(&tx, &asset_id, CAP_YOLOX, "failed", &now)?;
                }
            }
            if need_faces || need_core {
                write_faces(&tx, library_id, &asset_id, vision_faces, embeddings.as_deref(), &now)?;
                if need_faces {
                    let faces_ok = preview.is_some() || vision.is_some();
                    mark_cap_status(&tx, &asset_id, CAP_FACES, if faces_ok { "done" } else { "failed" }, &now)?;
                }
            }
            if need_siglip {
                if let Some(ref vec) = semantic_vec {
                    siglip2::persist_semantic_vector(&tx, library_id, &asset_id, vec, &now)?;
                    mark_cap_status(&tx, &asset_id, CAP_SIGLIP2, "done", &now)?;
                    advance_job(&tx, library_id, "semantic_embed", false, &now)?;
                } else {
                    mark_cap_status(&tx, &asset_id, CAP_SIGLIP2, "failed", &now)?;
                    advance_job(&tx, library_id, "semantic_embed", true, &now)?;
                }
            }
            if need_auto_tags {
                semantic_tags::backfill_or_infer_auto_tags(
                    &tx, library_id, &asset_id, semantic_vec.as_deref(), nsfw_prob, &lexicon, &now,
                )?;
            }
            if need_quality {
                if let Some(ref fp) = fingerprint {
                    media_quality::persist_fingerprint_and_cluster(&tx, library_id, &asset_id, fp, &now)?;
                    mark_cap_status(&tx, &asset_id, CAP_QUALITY, "done", &now)?;
                } else {
                    mark_cap_status(&tx, &asset_id, CAP_QUALITY, "failed", &now)?;
                }
            }

            tx.commit()?;
            processed += 1;
        }
        Ok(processed)
    }
}

fn load_done_caps(conn: &Connection, asset_id: &str) -> Result<HashMap<String, String>> {
    let mut stmt = conn.prepare(
        "SELECT capability, model_version FROM analysis_capability_state
         WHERE asset_id = ?1 AND status IN ('done', 'failed')",
    )?;
    let map = stmt
        .query_map([asset_id], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))?
        .collect::<rusqlite::Result<HashMap<_, _>>>()?;
    Ok(map)
}

fn mark_cap_status(tx: &Transaction<'_>, asset_id: &str, cap: (&str, &str), status: &str, now: &str) -> Result<()> {
    tx.execute(
        "INSERT OR REPLACE INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
         VALUES(?1, ?2, ?3, ?4, ?5)",
        params![asset_id, cap.0, cap.1, status, now],
    )?;
    Ok(())
}

fn write_ocr(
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
        tx.execute("UPDATE fts_asset_search SET ocr_text = ?1 WHERE asset_id = ?2", params![crate::text_index::tokenize(&summary), asset_id])?;
    } else {
        tx.execute("UPDATE fts_asset_search SET ocr_text = '' WHERE asset_id = ?1", [asset_id])?;
    }
    Ok(())
}

fn write_faces(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    vision_faces: &[crate::vision_ocr::DetectedFace],
    embeddings: Option<&[crate::onnx_analysis::FaceEmbedding]>,
    now: &str,
) -> Result<()> {
    let (ext, count, conf, payload) = if let Some(embs) = embeddings {
        let avg = if embs.is_empty() { 0.0 } else { embs.iter().map(|f| f.confidence).sum::<f32>() / embs.len() as f32 };
        let items = embs.iter().enumerate().map(|(i, f)| {
            let id = crate::faces::assign_face_identity(tx, library_id, asset_id, i, f)?;
            let name = tx.query_row("SELECT display_name FROM analysis_face_identities WHERE identity_id = ?1", [&id], |r| r.get::<_, Option<String>>(0))?;
            Ok(json!({"ordinal": i, "confidence": f.confidence, "identity_id": id, "display_name": name, "box": {"x": f.x, "y": f.y, "width": f.width, "height": f.height}, "embedding_model": "sface"}))
        }).collect::<Result<Vec<_>>>()?;
        ("yunet_sface", embs.len(), avg, json!({"extractor": "yunet_sface", "embedding_model": "opencv_zoo_sface_2021dec", "faces": items}))
    } else {
        let avg = if vision_faces.is_empty() { 0.0 } else { vision_faces.iter().map(|f| f.confidence).sum::<f32>() / vision_faces.len() as f32 };
        let items: Vec<_> = vision_faces.iter().map(|f| json!({"confidence": f.confidence, "box": {"x": f.x, "y": f.y, "width": f.width, "height": f.height}})).collect();
        ("apple_vision", vision_faces.len(), avg, json!({"extractor": "apple_vision_face_rectangles", "faces": items}))
    };
    upsert_signal(tx, &format!("signal-{asset_id}-faces"), asset_id, "face_summary", ext, "1", Some(conf), Some(&format!("检测到 {count} 张人脸")), &payload.to_string(), now)
}

fn write_provenance(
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
            tx.execute("UPDATE fts_asset_search SET ai_provenance_text = trim(coalesce(ai_provenance_text, '') || ' ' || ?1) WHERE asset_id = ?2", params![format!("C2PA {state}"), asset_id])?;
            if matches!(state, "valid" | "trusted") {
                tx.execute("UPDATE logical_assets SET ai_provenance_kind = 'c2pa_verified', updated_at = ?1 WHERE asset_id = ?2 AND ai_provenance_kind != 'ai_generated'", params![now, asset_id])?;
            }
        }
        signed_ai = c2pa.digital_sources.iter().find_map(|s| crate::metadata::generator(s)).filter(|_| matches!(c2pa.validation_state.as_deref(), Some("valid" | "trusted")));
    }
    let label = generator.or(signed_ai);
    if let Some(label) = label {
        tx.execute("UPDATE logical_assets SET ai_provenance_kind = 'ai_generated', updated_at = ?1 WHERE asset_id = ?2", params![now, asset_id])?;
        tx.execute("UPDATE fts_asset_search SET ai_provenance_text = trim(coalesce(ai_provenance_text, '') || ' ' || ?1) WHERE asset_id = ?2", params![crate::text_index::tokenize(label), asset_id])?;
    }
    upsert_signal(tx, &format!("analysis-{asset_id}"), asset_id, "ai_provenance", "potags-analysis-v2", "2", None, label, &json!({"generator": label, "errors": errors}).to_string(), now)
}
