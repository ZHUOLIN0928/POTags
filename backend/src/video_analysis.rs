use crate::{
    db::Database,
    onnx_analysis,
    scheduler::{advance_job, pending_asset_paths, upsert_signal},
    siglip2,
    speech_asr::{self, VideoTranscript},
    text_index::tokenize,
    video_io::{self, VideoProbe},
    video_pipeline, vision_ocr, Engine,
};
use anyhow::Result;
use rusqlite::{params, Connection, Transaction};
use serde_json::{json, Value};
use std::{collections::BTreeSet, path::Path};

pub const CAP_VIDEO_TIMELINE: (&str, &str) = ("video_timeline", "v1");
pub const CAP_VIDEO_SIGLIP2: (&str, &str) = ("video_siglip2", siglip2::SIGLIP2_MODEL_NAME);
const VIDEO_SEGMENT_MIN_SEMANTIC_SCORE: f32 = 0.045;

#[derive(Debug)]
pub struct AnalyzedSegment {
    pub start_ms: u64,
    pub end_ms: u64,
    pub keyframe_ms: u64,
    pub sharpness_score: f32,
    pub has_audio: bool,
    pub ocr_text: String,
    pub objects: Vec<String>,
    pub embedding: Option<Vec<f32>>,
}

#[derive(Debug)]
pub struct AnalyzedVideo {
    pub probe: VideoProbe,
    pub sampled_frames: usize,
    pub dropped_blurry: usize,
    pub merged_redundant: usize,
    pub audio_ranges: Vec<(u64, u64)>,
    pub segments: Vec<AnalyzedSegment>,
    pub mean_embedding: Option<Vec<f32>>,
    pub summary_ocr: String,
    pub obj_summary: String,
    pub transcript: VideoTranscript,
    pub run_siglip: bool,
    pub max_nsfw_prob: Option<f32>,
    pub faces: Vec<onnx_analysis::FaceEmbedding>,
}

/// 无锁计算阶段：AVFoundation 单解码器批量抽帧 + 去冗余 + Phase 1 高精度 OCR + Phase 2 复用照片模型（SigLIP2 / YOLOX）。
pub fn extract_and_analyze_video(path: &Path) -> Result<AnalyzedVideo> {
    let mut unloaded = false;
    let p1 = extract_video_phase1(path, &mut unloaded)?;
    Ok(analyze_video_phase2(p1))
}

struct VideoPhase1 {
    probe: VideoProbe,
    sampled_frames: usize,
    dropped_blurry: usize,
    merged_redundant: usize,
    audio_ranges: Vec<(u64, u64)>,
    transcript: VideoTranscript,
    segments: Vec<video_pipeline::KeyframeSegment>,
    seg_ocrs: Vec<String>,
    all_ocr: Vec<String>,
}

fn extract_video_phase1(path: &Path, unloaded_for_vision: &mut bool) -> Result<VideoPhase1> {
    let probe = video_io::probe(path)?;
    let extraction = video_pipeline::extract_keyframe_segments(path, &probe)?;
    let audio_ranges = if probe.has_audio {
        video_io::extract_audio_activity(path, 128)
    } else {
        Vec::new()
    };
    let transcript = speech_asr::transcribe_video_offline(
        path,
        probe.duration_ms,
        probe.has_audio && !audio_ranges.is_empty(),
    );

    let mut all_ocr: Vec<String> = Vec::new();
    let mut seg_ocrs: Vec<String> = Vec::with_capacity(extraction.segments.len());
    for seg in &extraction.segments {
        let ocr_res = match vision_ocr::recognize_rgb_accurate(&seg.frame) {
            Ok(ls) => Ok(ls),
            Err(e) => {
                if !*unloaded_for_vision && format!("{e:#}").contains("CRImageReaderError") {
                    *unloaded_for_vision = true;
                    // 第 1 级：先仅释放占用 CoreML/ANE 的会话，保留冷加载昂贵的 CPU SigLIP2/NSFW 会话
                    let _ = crate::onnx_yolox::force_unload();
                    let _ = crate::onnx_faces::force_unload();
                    vision_ocr::recognize_rgb_accurate(&seg.frame).or_else(|e2| {
                        if format!("{e2:#}").contains("CRImageReaderError") {
                            let _ = crate::onnx_nsfw::force_unload();
                            let _ = siglip2::force_unload();
                            vision_ocr::recognize_rgb_accurate(&seg.frame)
                                .or_else(|_| vision_ocr::recognize_rgb(&seg.frame))
                        } else {
                            vision_ocr::recognize_rgb(&seg.frame)
                        }
                    })
                } else {
                    vision_ocr::recognize_rgb(&seg.frame)
                }
            }
        };
        let ocr_text = ocr_res
            .map(|ls| ls.into_iter().map(|l| l.text).collect::<Vec<_>>().join(" "))
            .unwrap_or_default();
        if !ocr_text.is_empty() && !all_ocr.contains(&ocr_text) {
            all_ocr.push(ocr_text.clone());
        }
        seg_ocrs.push(ocr_text);
    }

    Ok(VideoPhase1 {
        probe,
        sampled_frames: extraction.sampled_frames,
        dropped_blurry: extraction.dropped_blurry,
        merged_redundant: extraction.merged_redundant,
        audio_ranges,
        transcript,
        segments: extraction.segments,
        seg_ocrs,
        all_ocr,
    })
}

fn analyze_video_phase2(p1: VideoPhase1) -> AnalyzedVideo {
    let run_yolo = onnx_analysis::yolo_available();
    let run_siglip = siglip2::vision_available();
    let run_nsfw = crate::onnx_nsfw::nsfw_available();
    let run_faces = onnx_analysis::faces_available();
    let mut segments = Vec::with_capacity(p1.segments.len());
    let mut all_objects: BTreeSet<String> = BTreeSet::new();
    let mut vec_sum: Vec<f32> = Vec::new();
    let mut vec_count = 0usize;

    // 共享同一份 224x224 CatmullRom 预处理张量给 SigLIP2 与（含人帧级联触发的）专用 NSFW 分类器
    let vit_tensors: Vec<Vec<f32>> = if (run_siglip || run_nsfw) && !p1.segments.is_empty() {
        p1.segments
            .iter()
            .map(|seg| onnx_analysis::preprocess_vit_224(&seg.frame))
            .collect()
    } else {
        Vec::new()
    };
    let seg_vecs: Vec<Option<Vec<f32>>> = if run_siglip && !vit_tensors.is_empty() {
        let vit_slices: Vec<&[f32]> = vit_tensors.iter().map(Vec::as_slice).collect();
        siglip2::embed_images_batch(&vit_slices).unwrap_or_else(|_| vec![None; p1.segments.len()])
    } else {
        vec![None; p1.segments.len()]
    };

    // YOLOX 前置级联门控：仅对检出 person 的最清晰代表帧（最多 3 帧）触发重型 YuNet/SFace 与 NSFW ViT，
    // 风景/夜景/航拍视频免冷启动重模型，兼顾召回精度与续航/内存红线。
    let mut person_candidates: Vec<(usize, f32, image::RgbImage)> = Vec::new();
    for (idx, ((seg, ocr_text), embedding)) in p1
        .segments
        .into_iter()
        .zip(p1.seg_ocrs.into_iter())
        .zip(seg_vecs.into_iter())
        .enumerate()
    {
        let objects: Vec<String> = if run_yolo {
            onnx_analysis::detect_objects(&seg.frame)
                .map(|ds| ds.into_iter().map(|d| d.label).collect::<BTreeSet<_>>().into_iter().collect())
                .unwrap_or_default()
        } else {
            Vec::new()
        };
        objects.iter().for_each(|o| { all_objects.insert(o.clone()); });
        if (run_faces || run_nsfw) && (!run_yolo || objects.iter().any(|o| o == "person")) {
            person_candidates.push((idx, seg.sharpness_score, seg.frame));
        }

        if let Some(ref v) = embedding {
            if vec_sum.is_empty() {
                vec_sum = vec![0.0; v.len()];
            }
            if vec_sum.len() == v.len() {
                for (acc, &val) in vec_sum.iter_mut().zip(v.iter()) {
                    *acc += val;
                }
                vec_count += 1;
            }
        }
        let has_audio = p1.audio_ranges.iter().any(|&(a0, a1)| a1 >= seg.start_ms && a0 <= seg.end_ms);
        segments.push(AnalyzedSegment {
            start_ms: seg.start_ms,
            end_ms: seg.end_ms,
            keyframe_ms: seg.keyframe_ms,
            sharpness_score: seg.sharpness_score,
            has_audio,
            ocr_text,
            objects,
            embedding,
        });
    }

    person_candidates.sort_by(|a, b| b.1.total_cmp(&a.1));
    person_candidates.truncate(3);
    let max_nsfw_prob: Option<f32> = if run_nsfw && !person_candidates.is_empty() && !vit_tensors.is_empty() {
        let nsfw_slices: Vec<&[f32]> = person_candidates
            .iter()
            .filter_map(|(idx, _, _)| vit_tensors.get(*idx).map(Vec::as_slice))
            .collect();
        crate::onnx_nsfw::classify_nsfw_batch(&nsfw_slices)
            .ok()
            .and_then(|probs| probs.into_iter().flatten().reduce(f32::max))
    } else {
        None
    };
    drop(vit_tensors);

    // 对筛选出的 Top-3 最清晰含人代表帧运行 YuNet+SFace，并在同视频内按余弦 >= 0.55 去重保留最佳代表脸
    let mut raw_faces: Vec<onnx_analysis::FaceEmbedding> = Vec::new();
    if run_faces && !person_candidates.is_empty() {
        for (_, _, frame) in person_candidates {
            if let Ok(found) = onnx_analysis::detect_faces_in_image(&frame) {
                raw_faces.extend(found);
            }
        }
    }
    raw_faces.sort_by(|a, b| b.quality_score.total_cmp(&a.quality_score));
    let mut faces: Vec<onnx_analysis::FaceEmbedding> = Vec::new();
    for face in raw_faces {
        let dup = faces
            .iter()
            .any(|kept| crate::face_model::dot_normalized(&kept.embedding, &face.embedding).unwrap_or(0.0) >= 0.55);
        if !dup {
            faces.push(face);
            if faces.len() >= 6 {
                break;
            }
        }
    }

    let mean_embedding = if vec_count > 0 && !vec_sum.is_empty() {
        let norm = vec_sum.iter().map(|v| v * v).sum::<f32>().sqrt();
        (norm > f32::EPSILON).then(|| {
            vec_sum.iter_mut().for_each(|v| *v /= norm);
            vec_sum
        })
    } else {
        None
    };

    let obj_labels: Vec<&str> = all_objects.iter().map(String::as_str).collect();
    let obj_summary = crate::semantic_tags::bilingual_summary_from_labels(&obj_labels);
    AnalyzedVideo {
        probe: p1.probe,
        sampled_frames: p1.sampled_frames,
        dropped_blurry: p1.dropped_blurry,
        merged_redundant: p1.merged_redundant,
        audio_ranges: p1.audio_ranges,
        segments,
        mean_embedding,
        summary_ocr: p1.all_ocr.join(" "),
        obj_summary,
        transcript: p1.transcript,
        run_siglip,
        max_nsfw_prob,
        faces,
    }
}

/// 毫秒级事务落盘：写入时间轴分段、视频级 SigLIP2 向量、OCR/画质/人脸/隐私分级信号与 FTS5 索引。
pub fn persist_analyzed_video(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    data: &AnalyzedVideo,
    now: &str,
) -> Result<Value> {
    let mut face_models = None;
    persist_analyzed_video_with_faces(tx, library_id, asset_id, data, &mut face_models, now)
}

fn persist_analyzed_video_with_faces(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    data: &AnalyzedVideo,
    face_models: &mut Option<Vec<crate::face_model::IdentityModel>>,
    now: &str,
) -> Result<Value> {
    tx.execute(
        "UPDATE logical_assets
         SET duration_ms = ?1, width = COALESCE(width, ?2), height = COALESCE(height, ?3), updated_at = ?4
         WHERE asset_id = ?5",
        params![data.probe.duration_ms as i64, data.probe.width as i64, data.probe.height as i64, now, asset_id],
    )?;
    tx.execute("DELETE FROM analysis_video_segments WHERE asset_id = ?1", [asset_id])?;

    let mut timeline_json = Vec::with_capacity(data.segments.len());
    for (idx, seg) in data.segments.iter().enumerate() {
        let obj_json = serde_json::to_string(&seg.objects)?;
        let blob = seg.embedding.as_deref().map(siglip2::encode_f32_blob);
        tx.execute(
            "INSERT INTO analysis_video_segments(
                asset_id, segment_idx, library_id, start_ms, end_ms, keyframe_ms,
                sharpness_score, has_audio_activity, ocr_text, objects_json, vector_blob, updated_at
             ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)",
            params![
                asset_id, idx as i64, library_id, seg.start_ms as i64, seg.end_ms as i64,
                seg.keyframe_ms as i64, seg.sharpness_score as f64, i64::from(seg.has_audio),
                seg.ocr_text, obj_json, blob, now
            ],
        )?;
        timeline_json.push(json!({
            "segment_idx": idx, "start_ms": seg.start_ms, "end_ms": seg.end_ms,
            "keyframe_ms": seg.keyframe_ms, "sharpness_score": (seg.sharpness_score * 10.0).round() / 10.0,
            "has_audio_activity": seg.has_audio, "ocr_text": seg.ocr_text, "objects": seg.objects,
        }));
    }

    let mut auto_tag_names: Vec<String> = Vec::new();
    if let Some(ref vec) = data.mean_embedding {
        siglip2::persist_semantic_vector(tx, library_id, asset_id, vec, now)?;
        if let Ok(lexicon) = crate::semantic_tags::load_lexicon_rows(tx) {
            if !lexicon.is_empty() {
                if let Ok(hits) = crate::semantic_tags::infer_and_persist_auto_tags(
                    tx, library_id, asset_id, vec, &lexicon, now,
                ) {
                    auto_tag_names = hits.into_iter().map(|h| h.tag).collect();
                }
            }
        }
    }
    let (fname_tok, loc_tok): (String, String) = tx
        .query_row(
            "SELECT primary_filename, coalesce(location_label, '') FROM logical_assets WHERE asset_id = ?1",
            [asset_id],
            |r| Ok((tokenize(&r.get::<_, String>(0)?), tokenize(&r.get::<_, String>(1)?))),
        )
        .unwrap_or_default();
    tx.execute(
        "INSERT INTO fts_asset_search(asset_id, primary_filename, location_label, ocr_text, ai_provenance_text, tags_text)
         SELECT asset_id, ?2, ?3, '', '', '' FROM logical_assets a
         WHERE asset_id = ?1 AND a.vault_state = 'none' AND a.is_deleted = 0
           AND NOT EXISTS (SELECT 1 FROM fts_asset_search f WHERE f.asset_id = a.asset_id)",
        params![asset_id, fname_tok, loc_tok],
    )?;
    if !data.summary_ocr.is_empty() {
        upsert_signal(
            tx, &format!("signal-{asset_id}-video-ocr"), asset_id, "ocr_text", "apple_vision_video",
            "1", Some(0.9), Some(&data.summary_ocr),
            &json!({"extractor": "apple_vision_video", "segments": timeline_json}).to_string(), now,
        )?;
        tx.execute("UPDATE fts_asset_search SET ocr_text = ?1 WHERE asset_id = ?2", params![tokenize(&data.summary_ocr), asset_id])?;
    }

    let avg_sharp = if data.segments.is_empty() {
        0.0
    } else {
        data.segments.iter().map(|s| s.sharpness_score).sum::<f32>() / data.segments.len() as f32
    };
    let timeline_payload = json!({
        "pipeline": "avfoundation_photo_reuse_v1",
        "duration_ms": data.probe.duration_ms,
        "width": data.probe.width,
        "height": data.probe.height,
        "fps": (data.probe.fps * 100.0).round() / 100.0,
        "has_audio": data.probe.has_audio,
        "sampled_frames": data.sampled_frames,
        "kept_segments": data.segments.len(),
        "dropped_blurry": data.dropped_blurry,
        "merged_redundant": data.merged_redundant,
        "audio_activity_segments": data.audio_ranges.iter().map(|(a, b)| json!([a, b])).collect::<Vec<_>>(),
        "asr_status": data.transcript.status,
        "asr_locale": data.transcript.locale,
        "asr_segment_count": data.transcript.segments.len(),
        "segments": timeline_json,
    });
    let summary = format!(
        "视频 {:.1}s · {} 关键段 · {}",
        data.probe.duration_ms as f64 / 1000.0,
        data.segments.len(),
        if data.obj_summary.is_empty() { "已索引" } else { &data.obj_summary }
    );
    upsert_signal(
        tx, &format!("signal-{asset_id}-video-timeline"), asset_id, "exif_extended",
        "potags_video_timeline", "1", Some(1.0), Some(&summary), &timeline_payload.to_string(), now,
    )?;
    speech_asr::persist_video_transcript(tx, library_id, asset_id, &data.transcript, now)?;
    let is_blurry = avg_sharp > 0.0 && avg_sharp < 38.0;
    upsert_signal(
        tx, &format!("signal-{asset_id}-quality"), asset_id, "quality_score",
        "potags_video_quality", "1", Some((avg_sharp / 250.0).clamp(0.0, 1.0)),
        Some(&format!("视频代表帧均锐度 {:.1}", avg_sharp)),
        &json!({
            "sharpness_score": (avg_sharp * 10.0).round() / 10.0,
            "is_blurry": is_blurry,
            "blur_reason": if is_blurry { "motion_or_defocus" } else { "none" },
        }).to_string(),
        now,
    )?;
    tx.execute(
        "INSERT OR REPLACE INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
         VALUES(?1, ?2, ?3, 'done', ?4)",
        params![asset_id, CAP_VIDEO_TIMELINE.0, CAP_VIDEO_TIMELINE.1, now],
    )?;
    if data.run_siglip {
        let sem_status = if data.mean_embedding.is_some() { "done" } else { "failed" };
        tx.execute(
            "INSERT OR REPLACE INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
             VALUES(?1, ?2, ?3, ?4, ?5)",
            params![asset_id, CAP_VIDEO_SIGLIP2.0, CAP_VIDEO_SIGLIP2.1, sem_status, now],
        )?;
    }
    if !data.faces.is_empty() {
        crate::scheduler_writers::write_faces(
            tx, library_id, asset_id, &[], Some(&data.faces), face_models, now,
        )?;
    }
    let privacy = crate::privacy_guard::evaluate_privacy_with_nsfw(
        &data.summary_ocr,
        &auto_tag_names,
        data.max_nsfw_prob,
    );
    let _ = crate::privacy_guard::persist_privacy_report(tx, asset_id, &privacy, now);
    advance_job(tx, library_id, "ocr_extract", false, now)?;
    advance_job(tx, library_id, "ai_provenance", false, now)?;
    if data.run_siglip {
        advance_job(tx, library_id, "semantic_embed", data.mean_embedding.is_none(), now)?;
    }
    Ok(timeline_payload)
}

/// 根据自然语言语义向量在已索引视频的时间轴分段中定位最匹配的秒级区间 `[start_ms, end_ms]`。
pub fn best_matching_segment(
    conn: &Connection,
    asset_id: &str,
    query_vec: &[f32],
) -> Result<Option<(u64, u64, f32)>> {
    let mut stmt = conn.prepare(
        "SELECT start_ms, end_ms, vector_blob FROM analysis_video_segments
         WHERE asset_id = ?1 AND vector_blob IS NOT NULL",
    )?;
    let mut best: Option<(u64, u64, f32)> = None;
    let mut rows = stmt.query([asset_id])?;
    while let Some(row) = rows.next()? {
        let (s, e) = (row.get::<_, i64>(0)?, row.get::<_, i64>(1)?);
        let blob = row.get_ref(2)?.as_blob()?;
        let score = crate::siglip2_vectors::dot_product_le_bytes(query_vec, blob);
        if score >= VIDEO_SEGMENT_MIN_SEMANTIC_SCORE && best.as_ref().is_none_or(|b| score > b.2) {
            best = Some((s.max(0) as u64, e.max(0) as u64, score));
        }
    }
    Ok(best)
}

impl Engine {
    pub(crate) fn run_video_analysis_batch(&self, library_id: &str, max: usize) -> Result<usize> {
        let (vcap, vver) = CAP_VIDEO_TIMELINE;
        let (scap, sver) = CAP_VIDEO_SIGLIP2;
        let sem_clause = if siglip2::vision_available() {
            format!(
                " OR NOT EXISTS (
                   SELECT 1 FROM analysis_capability_state c
                   WHERE c.asset_id = f.asset_id AND c.capability = '{scap}' AND c.model_version = '{sver}'
                     AND c.status IN ('done', 'failed')
               )"
            )
        } else {
            String::new()
        };
        let sql = format!(
            "SELECT f.asset_id, r.abs_path, f.rel_path FROM file_instances f
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             JOIN logical_assets a ON a.asset_id = f.asset_id
             WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
               AND f.hash_state = 'verified' AND a.media_kind = 'video'
               AND a.vault_state = 'none' AND a.is_deleted = 0
               AND (NOT EXISTS (
                   SELECT 1 FROM analysis_capability_state c
                   WHERE c.asset_id = f.asset_id AND c.capability = '{vcap}' AND c.model_version = '{vver}'
                     AND c.status IN ('done', 'failed')
               ){sem_clause})
             ORDER BY f.created_at LIMIT ?2"
        );
        let pending = self.with_read_conn(|conn| pending_asset_paths(conn, &sql, library_id, max))?;
        if pending.is_empty() {
            return Ok(0);
        }
        if siglip2::text_available() {
            let _ = self.load_or_build_lexicon();
        }
        // 整批视频先统一完成 Phase 1（硬件抽帧 + 音频 + ASR + Vision OCR），再统一跑 Phase 2（SigLIP2 + YOLOX），
        // 彻底消除跨视频的 ONNX 模型反复卸载与重装抖动。
        let mut unloaded_for_vision = false;
        let phase1: Vec<(String, Result<VideoPhase1>)> = pending
            .into_iter()
            .map(|(asset_id, path)| {
                let res = extract_video_phase1(&path, &mut unloaded_for_vision);
                (asset_id, res)
            })
            .collect();
        let analyzed_batch: Vec<(String, Result<AnalyzedVideo>)> = phase1
            .into_iter()
            .map(|(asset_id, res)| (asset_id, res.map(analyze_video_phase2)))
            .collect();

        let mut processed = 0;
        let mut any_new_faces = false;
        let mut db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        let tx = db.tx()?;
        let now = Database::now();
        let mut face_models = None;
        for (asset_id, analyzed) in analyzed_batch {
            match analyzed {
                Ok(data) => {
                    if !data.faces.is_empty() {
                        any_new_faces = true;
                    }
                    persist_analyzed_video_with_faces(&tx, library_id, &asset_id, &data, &mut face_models, &now)?;
                }
                Err(_) => {
                    tx.execute(
                        "INSERT OR REPLACE INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
                         VALUES(?1, ?2, ?3, 'failed', ?4)",
                        params![asset_id, vcap, vver, now],
                    )?;
                    if siglip2::vision_available() {
                        tx.execute(
                            "INSERT OR REPLACE INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
                             VALUES(?1, ?2, ?3, 'failed', ?4)",
                            params![asset_id, scap, sver, now],
                        )?;
                        advance_job(&tx, library_id, "semantic_embed", true, &now)?;
                    }
                    advance_job(&tx, library_id, "ocr_extract", true, &now)?;
                    advance_job(&tx, library_id, "ai_provenance", true, &now)?;
                }
            }
            processed += 1;
        }
        if any_new_faces {
            let _ = crate::faces::consolidate_fragmented_identities(&tx, library_id);
        }
        tx.commit()?;
        Ok(processed)
    }
}
