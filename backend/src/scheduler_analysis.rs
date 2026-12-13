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
    pub(crate) fn run_image_analysis_batch_filtered(
        &self,
        library_id: &str,
        max: usize,
        paused_types: &std::collections::HashSet<String>,
    ) -> Result<usize> {
        let pause_core = paused_types.contains("ocr_extract") && paused_types.contains("ai_provenance");
        let pause_siglip = paused_types.contains("semantic_embed");
        if pause_core && pause_siglip {
            return Ok(0);
        }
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
        if pending.is_empty() {
            return Ok(0);
        }
        let lexicon = if siglip2::text_available() && !pause_siglip {
            self.load_or_build_lexicon()
        } else {
            Vec::new()
        };

        // 预读取每个待分析资产的能力掩码，将 CPU/Vision/ImageIO/ONNX 计算完全移出 DB 锁并按 worker_concurrency 并发执行
        struct WorkItem {
            asset_id: String,
            path: std::path::PathBuf,
            need_core: bool,
            need_quality: bool,
            need_yolo: bool,
            need_faces: bool,
            need_siglip: bool,
            need_privacy: bool,
            need_auto_tags: bool,
        }
        let mut work_items = Vec::with_capacity(pending.len());
        {
            let db = self.db.lock().unwrap();
            for (asset_id, path) in pending {
                let done_caps = load_done_caps(&db.conn, &asset_id)?;
                let need_core = !pause_core && done_caps.get(CAP_CORE.0).map(String::as_str) != Some(CAP_CORE.1);
                let need_quality = !pause_core && done_caps.get(CAP_QUALITY.0).map(String::as_str) != Some(CAP_QUALITY.1);
                let need_yolo = !pause_core
                    && crate::onnx_analysis::yolo_available()
                    && done_caps.get(CAP_YOLOX.0).map(String::as_str) != Some(CAP_YOLOX.1);
                let need_faces = !pause_core
                    && crate::onnx_analysis::faces_available()
                    && done_caps.get(CAP_FACES.0).map(String::as_str) != Some(CAP_FACES.1);
                let need_siglip = !pause_siglip
                    && siglip2::vision_available()
                    && done_caps.get(CAP_SIGLIP2.0).map(String::as_str) != Some(CAP_SIGLIP2.1);
                let need_privacy = !pause_core
                    && done_caps.get(crate::privacy_guard::CAP_PRIVACY_GUARD.0).map(String::as_str)
                        != Some(crate::privacy_guard::CAP_PRIVACY_GUARD.1);
                let need_auto_tags = need_privacy
                    || (!pause_siglip
                        && !lexicon.is_empty()
                        && done_caps.get(CAP_AUTO_TAGS.0).map(String::as_str) != Some(CAP_AUTO_TAGS.1));
                if !(need_core || need_quality || need_yolo || need_faces || need_siglip || need_privacy || need_auto_tags) {
                    continue;
                }
                work_items.push(WorkItem {
                    asset_id,
                    path,
                    need_core,
                    need_quality,
                    need_yolo,
                    need_faces,
                    need_siglip,
                    need_privacy,
                    need_auto_tags,
                });
            }
        }
        if work_items.is_empty() {
            return Ok(0);
        }

        struct ComputedItem {
            work: WorkItem,
            core_errors: Vec<String>,
            vision: Option<crate::vision_ocr::ImageAnalysis>,
            preview_ok: bool,
            nsfw_prob: Option<f32>,
            objects: Option<Vec<crate::onnx_analysis::ObjectDetection>>,
            run_sface: bool,
            sface_errored: bool,
            embeddings: Option<Vec<crate::onnx_analysis::FaceEmbedding>>,
            fingerprint: Option<media_quality::MediaFingerprint>,
            semantic_vec: Option<Vec<f32>>,
            generator: Option<&'static str>,
            c2pa: Option<crate::provenance::C2paVerification>,
        }

        let compute_one = |work: WorkItem| -> ComputedItem {
            let mut core_errors: Vec<String> = Vec::new();
            let vision = if work.need_core || work.need_quality || work.need_faces {
                match crate::vision_ocr::analyze(&work.path) {
                    Ok(v) => Some(v),
                    Err(e) => {
                        core_errors.push(format!("{e:#}"));
                        None
                    }
                }
            } else {
                None
            };
            let preview = if work.need_quality || work.need_yolo || work.need_faces || work.need_siglip || work.need_privacy {
                crate::pixels::preview(&work.path).ok()
            } else {
                None
            };
            let nsfw_prob = if work.need_privacy {
                preview
                    .as_ref()
                    .and_then(|img| crate::onnx_nsfw::classify_nsfw_probability(img).ok().flatten())
            } else {
                None
            };
            let objects = if work.need_yolo {
                preview
                    .as_ref()
                    .and_then(|img| crate::onnx_analysis::detect_objects(img).ok())
            } else {
                None
            };
            let vision_faces = vision.as_ref().map(|v| v.faces.as_slice()).unwrap_or_default();
            // 降低前置门控阈值（0.75 -> 0.55）防止 Vision 漏检侧脸/小脸时跳过更强的 YuNet+SFace
            let run_sface = work.need_faces && (vision.is_none() || vision_faces.iter().any(|f| f.confidence >= 0.55));
            let mut sface_errored = false;
            let embeddings = if run_sface {
                match preview.as_ref() {
                    Some(img) => match crate::onnx_analysis::detect_faces_and_embed(&work.path, img) {
                        Ok(v) if !v.is_empty() => Some(v),
                        Ok(_) => None,
                        Err(_) => {
                            sface_errored = true;
                            None
                        }
                    },
                    None => {
                        sface_errored = true;
                        None
                    }
                }
            } else {
                None
            };
            let fingerprint = if work.need_quality {
                preview
                    .as_ref()
                    .map(|img| media_quality::compute_fingerprint(img, vision.as_ref().and_then(|v| v.aesthetics)))
            } else {
                None
            };
            let semantic_vec = if work.need_siglip {
                preview
                    .as_ref()
                    .and_then(|img| siglip2::embed_image(img).ok())
            } else {
                None
            };
            let (generator, c2pa) = if work.need_core {
                let gen = crate::metadata::detect(&work.path).unwrap_or_else(|e| {
                    core_errors.push(e.to_string());
                    None
                });
                let c2pa = crate::provenance::verify_c2pa(&work.path).unwrap_or_else(|e| {
                    core_errors.push(e.to_string());
                    Default::default()
                });
                (gen, Some(c2pa))
            } else {
                (None, None)
            };
            ComputedItem {
                work,
                core_errors,
                vision,
                preview_ok: preview.is_some(),
                nsfw_prob,
                objects,
                run_sface,
                sface_errored,
                embeddings,
                fingerprint,
                semantic_vec,
                generator,
                c2pa,
            }
        };

        let workers = crate::model_lifecycle::runtime_performance_config()
            .worker_concurrency
            .clamp(1, 4)
            .min(work_items.len());
        let computed: Vec<ComputedItem> = if workers <= 1 {
            work_items.into_iter().map(compute_one).collect()
        } else {
            let chunk_len = work_items.len().div_ceil(workers);
            let mut chunks: Vec<Vec<WorkItem>> = Vec::with_capacity(workers);
            let mut iter = work_items.into_iter();
            loop {
                let chunk: Vec<WorkItem> = iter.by_ref().take(chunk_len).collect();
                if chunk.is_empty() {
                    break;
                }
                chunks.push(chunk);
            }
            std::thread::scope(|scope| {
                let handles: Vec<_> = chunks
                    .into_iter()
                    .map(|chunk| scope.spawn(move || chunk.into_iter().map(compute_one).collect::<Vec<_>>()))
                    .collect();
                handles
                    .into_iter()
                    .flat_map(|h| h.join().unwrap_or_default())
                    .collect()
            })
        };

        let mut processed = 0usize;
        let mut any_new_faces = false;
        for item in computed {
            let work = item.work;
            let asset_id = work.asset_id;
            let vision_faces = item.vision.as_ref().map(|v| v.faces.as_slice()).unwrap_or_default();

            let mut db = self.db.lock().unwrap();
            let tx = db.tx()?;
            let now = Database::now();
            tx.execute(
                "INSERT INTO fts_asset_search(asset_id, primary_filename, location_label, ocr_text, ai_provenance_text, tags_text)
                 SELECT asset_id, primary_filename, coalesce(location_label, ''), '', '', '' FROM logical_assets a
                 WHERE asset_id = ?1 AND a.vault_state = 'none' AND a.is_deleted = 0
                   AND NOT EXISTS (SELECT 1 FROM fts_asset_search f WHERE f.asset_id = a.asset_id)",
                [&asset_id],
            )?;

            if work.need_core {
                let text = item.vision.as_ref().map(|v| v.text.as_slice()).unwrap_or_default();
                write_ocr(&tx, &asset_id, text, &now)?;
                write_provenance(&tx, &asset_id, item.generator, item.c2pa.as_ref(), &item.core_errors, &now)?;
                mark_cap_status(&tx, &asset_id, CAP_CORE, if item.vision.is_some() { "done" } else { "failed" }, &now)?;
                advance_job(&tx, library_id, "ocr_extract", item.vision.is_none(), &now)?;
                advance_job(&tx, library_id, "ai_provenance", !item.core_errors.is_empty(), &now)?;
            }
            if work.need_yolo {
                if let Some(ref objs) = item.objects {
                    semantic_tags::write_bilingual_objects(&tx, &asset_id, objs, &now)?;
                    mark_cap_status(&tx, &asset_id, CAP_YOLOX, "done", &now)?;
                } else {
                    mark_cap_status(&tx, &asset_id, CAP_YOLOX, "failed", &now)?;
                }
            }
            if work.need_faces || work.need_core {
                if item.embeddings.as_ref().is_some_and(|e| !e.is_empty()) {
                    any_new_faces = true;
                }
                write_faces(&tx, library_id, &asset_id, vision_faces, item.embeddings.as_deref(), &now)?;
                if work.need_faces {
                    // 只有 SFace 未报错且实际完成（或 Vision 已确认无人脸）才允许标 done，绝不把报错吞成 done
                    let faces_ok = !item.sface_errored
                        && (item.embeddings.is_some()
                            || (item.run_sface && item.preview_ok)
                            || (!item.run_sface && item.vision.is_some()));
                    mark_cap_status(&tx, &asset_id, CAP_FACES, if faces_ok { "done" } else { "failed" }, &now)?;
                }
            }
            if work.need_siglip {
                if let Some(ref vec) = item.semantic_vec {
                    siglip2::persist_semantic_vector(&tx, library_id, &asset_id, vec, &now)?;
                    mark_cap_status(&tx, &asset_id, CAP_SIGLIP2, "done", &now)?;
                    advance_job(&tx, library_id, "semantic_embed", false, &now)?;
                } else {
                    mark_cap_status(&tx, &asset_id, CAP_SIGLIP2, "failed", &now)?;
                    advance_job(&tx, library_id, "semantic_embed", true, &now)?;
                }
            }
            if work.need_auto_tags {
                semantic_tags::backfill_or_infer_auto_tags(
                    &tx, library_id, &asset_id, item.semantic_vec.as_deref(), item.nsfw_prob, &lexicon, &now,
                )?;
            }
            if work.need_quality {
                if let Some(ref fp) = item.fingerprint {
                    media_quality::persist_fingerprint_and_cluster(&tx, library_id, &asset_id, fp, &now)?;
                    mark_cap_status(&tx, &asset_id, CAP_QUALITY, "done", &now)?;
                } else {
                    mark_cap_status(&tx, &asset_id, CAP_QUALITY, "failed", &now)?;
                }
            }

            tx.commit()?;
            processed += 1;
        }
        // 批次内有新人脸入库后，顺手跑一次保守二阶互近邻全连接凝聚，在不误并前提下收拢碎片簇
        if any_new_faces {
            let mut db = self.db.lock().unwrap();
            if let Ok(tx) = db.tx() {
                let _ = crate::faces::consolidate_fragmented_identities(&tx, library_id);
                let _ = tx.commit();
            };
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
        // 清理旧的 apple_vision face_summary，避免同资产残留双份 face_summary
        let _ = tx.execute(
            "DELETE FROM asset_signals WHERE asset_id = ?1 AND signal_type = 'face_summary' AND extractor_name = 'apple_vision'",
            [asset_id],
        );
        let avg = if embs.is_empty() { 0.0 } else { embs.iter().map(|f| f.confidence).sum::<f32>() / embs.len() as f32 };
        let items = embs.iter().enumerate().map(|(i, f)| {
            let id = crate::faces::assign_face_identity(tx, library_id, asset_id, i, f)?;
            let name = tx.query_row("SELECT display_name FROM analysis_face_identities WHERE identity_id = ?1", [&id], |r| r.get::<_, Option<String>>(0))?;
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
