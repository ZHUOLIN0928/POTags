use crate::{
    db::Database,
    media_quality,
    scheduler::{advance_job, complete_job_if_empty},
    scheduler_writers::{
        ensure_fts_row, load_done_caps, mark_cap_status, mark_cap_transient_or_failed, par_map,
        write_faces, write_ocr, write_provenance,
    },
    semantic_tags::{self, CAP_AUTO_TAGS},
    siglip2, Engine,
};
use anyhow::Result;
use rusqlite::Connection;

const CAP_CORE: (&str, &str) = ("core_vision", "v2");
const CAP_QUALITY: (&str, &str) = ("quality_dedup", "v2");
const CAP_YOLOX: (&str, &str) = ("yolox", "2022nov");
const CAP_FACES: (&str, &str) = ("faces_sface", "yunet_sface_v1");
const CAP_SIGLIP2: (&str, &str) = ("siglip2", siglip2::SIGLIP2_MODEL_NAME);

fn active_capabilities_filtered(pause_core: bool, pause_siglip: bool) -> Vec<(&'static str, &'static str)> {
    let mut caps = Vec::new();
    if !pause_core {
        caps.extend_from_slice(&[CAP_CORE, CAP_QUALITY, crate::privacy_guard::active_privacy_cap()]);
        if crate::onnx_analysis::yolo_available() {
            caps.push(CAP_YOLOX);
        }
        if crate::onnx_analysis::faces_available() {
            caps.push(CAP_FACES);
        }
    }
    if !pause_siglip && siglip2::vision_available() {
        caps.push(CAP_SIGLIP2);
        if siglip2::text_available() {
            caps.push(CAP_AUTO_TAGS);
        }
    }
    caps
}

fn predicate_for_caps(caps: &[(&str, &str)]) -> String {
    let clauses: Vec<String> = caps
        .iter()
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
    // 核心视觉/OCR/溯源/隐私完成状态独立于可选的 SigLIP2/ONNX 语义模型，不被缺失或暂停的语义模型卡住
    let core_missing = predicate_for_caps(&[CAP_CORE, CAP_QUALITY, crate::privacy_guard::active_privacy_cap()]);
    let core_pending = format!(
        "SELECT 1 FROM file_instances f
         JOIN watch_roots r ON r.root_id = f.watch_root_id
         JOIN logical_assets a ON a.asset_id = f.asset_id
         WHERE r.library_id = ?2 AND r.is_online = 1 AND f.role = 'primary'
           AND f.hash_state IN ('pending', 'verified')
           AND a.vault_state = 'none' AND a.is_deleted = 0
           AND ((a.media_kind != 'video' AND {core_missing})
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
        complete_job_if_empty(conn, library_id, kind, &core_pending, now)?;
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
            vcap = crate::video_analysis::CAP_VIDEO_SIGLIP2.0,
            vver = crate::video_analysis::CAP_VIDEO_SIGLIP2.1,
        );
        complete_job_if_empty(conn, library_id, "semantic_embed", &sem_pending, now)?;
    } else {
        let msg = if !siglip2::vision_installed() {
            "未检测到 SigLIP2 模型文件，请在设置中下载"
        } else {
            "已关闭 SigLIP2 模型推理开关"
        };
        let _ = conn.execute(
            "UPDATE background_jobs SET status = 'paused', current_item_label = ?1, updated_at = ?2
             WHERE library_id = ?3 AND job_type = 'semantic_embed' AND status IN ('queued', 'running')",
            rusqlite::params![msg, now, library_id],
        );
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
        let active_caps = active_capabilities_filtered(pause_core, pause_siglip);
        if active_caps.is_empty() {
            return Ok(0);
        }
        let missing = predicate_for_caps(&active_caps);
        let sql = format!(
            "SELECT f.asset_id, r.abs_path, f.rel_path FROM file_instances f
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             JOIN logical_assets a ON a.asset_id = f.asset_id
             WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
               AND f.hash_state = 'verified' AND a.media_kind != 'video'
               AND a.vault_state = 'none' AND a.is_deleted = 0
               AND {missing}
             ORDER BY COALESCE(a.captured_at, a.imported_at) DESC, a.asset_id DESC LIMIT ?2"
        );
        let pending = self.with_read_conn(|conn| {
            crate::scheduler::pending_asset_paths(conn, &sql, library_id, max)
        })?;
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
        let work_items: Vec<WorkItem> = self.with_read_conn(|conn| {
            let mut items = Vec::with_capacity(pending.len());
            for (asset_id, path) in pending {
                let done_caps = load_done_caps(conn, &asset_id)?;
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
                let priv_cap = crate::privacy_guard::active_privacy_cap();
                let need_privacy = !pause_core
                    && done_caps.get(priv_cap.0).map(String::as_str) != Some(priv_cap.1);
                let need_auto_tags = need_privacy
                    || (!pause_siglip
                        && !lexicon.is_empty()
                        && done_caps.get(CAP_AUTO_TAGS.0).map(String::as_str) != Some(CAP_AUTO_TAGS.1));
                if !(need_core || need_quality || need_yolo || need_faces || need_siglip || need_privacy || need_auto_tags) {
                    continue;
                }
                items.push(WorkItem {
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
            Ok(items)
        })?;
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

        // Phase 1：先并行完成预览解码 + Apple Vision + 质量/哈希 + 元数据/C2PA，若遇 CoreML/ANE 内存争用则卸载重型 ORT 会话后自动重跑一次
        struct Phase1Item {
            work: WorkItem,
            preview: Option<image::RgbImage>,
            vit_224: Option<Vec<f32>>,
            vision: Option<crate::vision_ocr::ImageAnalysis>,
            vision_used_fallback: bool,
            fingerprint: Option<media_quality::MediaFingerprint>,
            generator: Option<&'static str>,
            c2pa: Option<crate::provenance::C2paVerification>,
            core_errors: Vec<String>,
        }
        let nsfw_on = crate::onnx_nsfw::nsfw_available();
        let unloaded_for_vision = std::sync::atomic::AtomicBool::new(false);
        let run_phase1 = |work: WorkItem| -> Phase1Item {
            let mut core_errors: Vec<String> = Vec::new();
            let preview = if work.need_quality || work.need_yolo || work.need_faces || work.need_siglip || work.need_privacy || work.need_core {
                crate::pixels::preview(&work.path).ok()
            } else {
                None
            };
            let mut vision_used_fallback = false;
            let vision = if work.need_core || work.need_quality || work.need_faces {
                match crate::vision_ocr::analyze(&work.path) {
                    Ok(v) => Some(v),
                    Err(e) => {
                        let msg = format!("{e:#}");
                        if msg.contains("CRImageReaderError") && !unloaded_for_vision.swap(true, std::sync::atomic::Ordering::AcqRel) {
                            // 第 1 级：先仅卸占用 CoreML/ANE 的会话，保留冷加载昂贵的 CPU SigLIP2/NSFW
                            let _ = crate::onnx_yolox::force_unload();
                            let _ = crate::onnx_faces::force_unload();
                        }
                        match crate::vision_ocr::analyze(&work.path) {
                            Ok(v) => Some(v),
                            Err(e2) => {
                                let res = if format!("{e2:#}").contains("CRImageReaderError") {
                                    let _ = crate::onnx_nsfw::force_unload();
                                    let _ = siglip2::force_unload();
                                    crate::vision_ocr::analyze(&work.path)
                                } else {
                                    Err(e2)
                                };
                                match res {
                                    Ok(v) => Some(v),
                                    Err(e3) => {
                                        core_errors.push(format!("{e3:#}"));
                                        if let Some(ref img) = preview {
                                            vision_used_fallback = true;
                                            Some(crate::vision_ocr::analyze_preview_fallback(&work.path, img))
                                        } else {
                                            None
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                None
            };
            let vit_224 = if work.need_siglip || (work.need_privacy && nsfw_on) {
                preview.as_ref().map(crate::onnx_analysis::preprocess_vit_224)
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
            Phase1Item {
                work,
                preview,
                vit_224,
                vision,
                vision_used_fallback,
                fingerprint,
                generator,
                c2pa,
                core_errors,
            }
        };

        let workers = crate::model_lifecycle::runtime_performance_config()
            .worker_concurrency
            .clamp(1, 4)
            .min(work_items.len());
        let phase1_items: Vec<Phase1Item> = par_map(work_items, workers, run_phase1);

        // Phase 2A：批量执行共享 224x224 张量的 SigLIP2 与 NSFW ViT 推理（chunk=8），完成后立即释放张量
        let mut batch_siglip: Vec<Option<Vec<f32>>> = vec![None; phase1_items.len()];
        let sig_idx: Vec<usize> = phase1_items
            .iter()
            .enumerate()
            .filter_map(|(i, p)| (p.work.need_siglip && p.vit_224.is_some()).then_some(i))
            .collect();
        let mut siglip_batch_errored = false;
        if !sig_idx.is_empty() {
            let slices: Vec<&[f32]> = sig_idx.iter().map(|&i| phase1_items[i].vit_224.as_deref().unwrap()).collect();
            match siglip2::embed_images_batch(&slices) {
                Ok(outs) => for (i, v) in sig_idx.into_iter().zip(outs) { batch_siglip[i] = v; },
                Err(e) => {
                    siglip_batch_errored = true;
                    eprintln!("[scheduler_analysis] SigLIP2 批量推理失败（本批暂不标 failed）: {e:#}");
                }
            }
        }
        let mut batch_nsfw: Vec<Option<f32>> = vec![None; phase1_items.len()];
        let nsfw_idx: Vec<usize> = phase1_items
            .iter()
            .enumerate()
            .filter_map(|(i, p)| (p.work.need_privacy && nsfw_on && p.vit_224.is_some()).then_some(i))
            .collect();
        if !nsfw_idx.is_empty() {
            let slices: Vec<&[f32]> = nsfw_idx.iter().map(|&i| phase1_items[i].vit_224.as_deref().unwrap()).collect();
            match crate::onnx_nsfw::classify_nsfw_batch(&slices) {
                Ok(outs) => for (i, v) in nsfw_idx.into_iter().zip(outs) { batch_nsfw[i] = v; },
                Err(e) => eprintln!("[scheduler_analysis] NSFW 批量推理失败: {e:#}"),
            }
        }
        let phase2_inputs: Vec<(Phase1Item, Option<Vec<f32>>, Option<f32>)> = phase1_items
            .into_iter()
            .zip(batch_siglip)
            .zip(batch_nsfw)
            .map(|((mut p1, sv), np)| {
                p1.vit_224 = None;
                (p1, sv, np)
            })
            .collect();

        // Phase 2B：并发执行 YOLOX 与 YuNet+SFace（裁图 I/O 与防混叠对齐均在模型锁外并行）
        let run_phase2 = |(p1, semantic_vec, nsfw_prob): (Phase1Item, Option<Vec<f32>>, Option<f32>)| -> (ComputedItem, bool) {
            let work = p1.work;
            let objects = if work.need_yolo {
                p1.preview
                    .as_ref()
                    .and_then(|img| crate::onnx_analysis::detect_objects(img).ok())
            } else {
                None
            };
            let vision_faces = p1.vision.as_ref().map(|v| v.faces.as_slice()).unwrap_or_default();
            let vision_clean = p1.vision.is_some() && !p1.vision_used_fallback;
            let vision_has_face = vision_faces.iter().any(|f| f.confidence >= 0.45);
            let yolo_has_person = objects
                .as_ref()
                .is_some_and(|objs| objs.iter().any(|o| o.label == "person" && o.confidence >= 0.35));
            let run_sface = work.need_faces
                && if vision_clean {
                    vision_has_face
                } else {
                    vision_has_face || yolo_has_person || objects.is_none()
                };
            let mut sface_errored = false;
            let embeddings = if run_sface {
                match p1.preview.as_ref() {
                    Some(img) => match crate::onnx_analysis::detect_faces_and_embed(&work.path, img) {
                        Ok(mut v) => {
                            if vision_clean && !vision_faces.is_empty() {
                                v.retain(|f| crate::scheduler_writers::vision_faces_match(f, vision_faces));
                            }
                            (!v.is_empty()).then_some(v)
                        }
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
            (
                ComputedItem {
                    work,
                    core_errors: p1.core_errors,
                    vision: p1.vision,
                    preview_ok: p1.preview.is_some(),
                    nsfw_prob,
                    objects,
                    run_sface,
                    sface_errored,
                    embeddings,
                    fingerprint: p1.fingerprint,
                    semantic_vec,
                    generator: p1.generator,
                    c2pa: p1.c2pa,
                },
                p1.vision_used_fallback,
            )
        };
        let computed: Vec<(ComputedItem, bool)> = par_map(phase2_inputs, workers, run_phase2);

        let mut processed = 0usize;
        let mut any_new_faces = false;
        // 整批合并为单次 SQLite 写事务，消除 24× fsync 抖动并显著缩短写锁总持有时间
        {
            let mut db = self.db.lock().unwrap_or_else(|e| e.into_inner());
            let tx = db.tx()?;
            let now = Database::now();
            let mut face_models = None;
            for (item, used_fallback) in computed {
                let work = item.work;
                let asset_id = work.asset_id;
                // 离锁计算期间资产可能被移出目录/软删/移入隐私库，落库前二次核验防止 FK 787
                if !crate::scheduler::asset_is_active(&tx, &asset_id)? {
                    continue;
                }
                let vision_faces = item.vision.as_ref().map(|v| v.faces.as_slice()).unwrap_or_default();

                ensure_fts_row(&tx, &asset_id)?;

                if work.need_core {
                    let text = item.vision.as_ref().map(|v| v.text.as_slice()).unwrap_or_default();
                    write_ocr(&tx, &asset_id, text, &now)?;
                    write_provenance(&tx, &asset_id, item.generator, item.c2pa.as_ref(), &item.core_errors, &now)?;
                    let mut ocr_failed = false;
                    if item.vision.is_some() && !used_fallback {
                        mark_cap_status(&tx, &asset_id, CAP_CORE, "done", &now)?;
                    } else if used_fallback {
                        mark_cap_status(&tx, &asset_id, CAP_CORE, "done", &now)?;
                    } else {
                        ocr_failed = mark_cap_transient_or_failed(&tx, &asset_id, CAP_CORE, &now)?;
                    }
                    advance_job(&tx, library_id, "ocr_extract", ocr_failed, &now)?;
                    advance_job(&tx, library_id, "ai_provenance", !item.core_errors.is_empty() && item.generator.is_none() && item.c2pa.is_none(), &now)?;
                }
                if work.need_yolo {
                    if let Some(ref objs) = item.objects {
                        semantic_tags::write_bilingual_objects(&tx, &asset_id, objs, &now)?;
                        mark_cap_status(&tx, &asset_id, CAP_YOLOX, "done", &now)?;
                    } else {
                        let _ = mark_cap_transient_or_failed(&tx, &asset_id, CAP_YOLOX, &now)?;
                    }
                }
                if work.need_faces || work.need_core {
                    if item.embeddings.as_ref().is_some_and(|e| !e.is_empty()) {
                        any_new_faces = true;
                    }
                    write_faces(&tx, library_id, &asset_id, vision_faces, item.embeddings.as_deref(), &mut face_models, &now)?;
                    if work.need_faces {
                        // 只有 SFace 未报错且实际完成（或 Vision 已确认无人脸）才允许标 done，绝不把报错吞成 done
                        let faces_ok = !item.sface_errored
                            && (item.embeddings.is_some()
                                || (item.run_sface && item.preview_ok)
                                || (!item.run_sface && item.vision.is_some()));
                        if faces_ok {
                            mark_cap_status(&tx, &asset_id, CAP_FACES, "done", &now)?;
                        } else {
                            let _ = mark_cap_transient_or_failed(&tx, &asset_id, CAP_FACES, &now)?;
                        }
                    }
                }
                if work.need_siglip {
                    if let Some(ref vec) = item.semantic_vec {
                        siglip2::persist_semantic_vector(&tx, library_id, &asset_id, vec, &now)?;
                        mark_cap_status(&tx, &asset_id, CAP_SIGLIP2, "done", &now)?;
                        advance_job(&tx, library_id, "semantic_embed", false, &now)?;
                    } else if !siglip_batch_errored {
                        let failed = mark_cap_transient_or_failed(&tx, &asset_id, CAP_SIGLIP2, &now)?;
                        advance_job(&tx, library_id, "semantic_embed", failed, &now)?;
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

                processed += 1;
            }
            // 批次内有新人脸入库后，在同一写事务尾部批量凝聚碎片簇（3 SQL 批量加载，零 N+1）
            if any_new_faces {
                let _ = crate::faces::maybe_consolidate_fragmented_identities(&tx, library_id);
            }
            tx.commit()?;
        }
        Ok(processed)
    }
}
