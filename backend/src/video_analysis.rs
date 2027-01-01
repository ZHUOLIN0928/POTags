use crate::{
    db::Database,
    onnx_analysis,
    scheduler::advance_job,
    scheduler_writers::par_map,
    siglip2,
    speech_asr::VideoTranscript,
    video_io::{
        self,
        audio::{analyze_audio, has_audio_overlap},
        VideoProbe,
    },
    video_persist::persist_analyzed_video_with_faces,
    video_pipeline, vision_ocr, Engine,
};
use anyhow::Result;
use std::{
    collections::BTreeSet,
    path::Path,
    sync::atomic::{AtomicBool, Ordering},
};

pub use crate::video_persist::{best_matching_segment, persist_analyzed_video};

pub use crate::video_pending::{CAP_VIDEO_SIGLIP2, CAP_VIDEO_TIMELINE};
pub(crate) const VIDEO_SEGMENT_MIN_SEMANTIC_SCORE: f32 = 0.045;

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
    pub siglip_only: bool,
    pub max_nsfw_prob: Option<f32>,
    pub faces: Vec<onnx_analysis::FaceEmbedding>,
}

/// 无锁计算阶段：AVFoundation 单解码器批量抽帧 + 去冗余 + Phase 1 高精度 OCR + Phase 2 复用照片模型（SigLIP2 / YOLOX / 人脸 / NSFW）。
pub fn extract_and_analyze_video(path: &Path) -> Result<AnalyzedVideo> {
    let unloaded = AtomicBool::new(false);
    let p1 = extract_video_phase1(path, &unloaded, false)?;
    let mut out = analyze_video_batch_phase2(vec![p1], 1);
    Ok(out.pop().expect("single video phase2"))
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
    siglip_only: bool,
}

fn extract_video_phase1(path: &Path, unloaded_for_vision: &AtomicBool, siglip_only: bool) -> Result<VideoPhase1> {
    let probe = video_io::probe(path)?;
    let extraction = video_pipeline::extract_keyframe_segments(path, &probe)?;
    if siglip_only {
        let seg_count = extraction.segments.len();
        return Ok(VideoPhase1 {
            probe,
            sampled_frames: extraction.sampled_frames,
            dropped_blurry: extraction.dropped_blurry,
            merged_redundant: extraction.merged_redundant,
            audio_ranges: Vec::new(),
            transcript: VideoTranscript {
                status: "skipped_backfill".into(),
                locale: String::new(),
                engine: String::new(),
                full_text: String::new(),
                segments: Vec::new(),
            },
            segments: extraction.segments,
            seg_ocrs: vec![String::new(); seg_count],
            all_ocr: Vec::new(),
            siglip_only: true,
        });
    }
    let (audio_ranges, transcript) = analyze_audio(path, &probe, video_io::checked_audio_activity);

    let mut all_ocr: Vec<String> = Vec::new();
    let mut seg_ocrs: Vec<String> = Vec::with_capacity(extraction.segments.len());
    for seg in &extraction.segments {
        let ocr_res = match vision_ocr::recognize_rgb_accurate(&seg.frame) {
            Ok(ls) => Ok(ls),
            Err(e) => {
                if !unloaded_for_vision.swap(true, Ordering::AcqRel)
                    && format!("{e:#}").contains("CRImageReaderError")
                {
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
            .map(|ls| {
                ls.into_iter()
                    .filter(|l| l.confidence >= 0.60)
                    .map(|l| l.text)
                    .collect::<Vec<_>>()
                    .join(" ")
            })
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
        siglip_only: false,
    })
}

/// 跨视频合并批级 Phase 2：
/// 1. 锁外并行完成全批所有视频代表帧的 224x224 CatmullRom 预处理；
/// 2. 合并单锁连跑 SigLIP2（batch=1 控 RSS）；
/// 3. YOLOX 前置级联门控选出每条视频最多 3 张最清晰含人代表帧，合并单锁连跑 NSFW 并提取去重人脸。
fn analyze_video_batch_phase2(batch: Vec<VideoPhase1>, workers: usize) -> Vec<AnalyzedVideo> {
    if batch.is_empty() {
        return Vec::new();
    }
    let run_yolo = onnx_analysis::yolo_available();
    let run_siglip = siglip2::vision_available();
    let run_nsfw = crate::onnx_nsfw::nsfw_available();
    let run_faces = onnx_analysis::faces_available();

    // 1. 跨视频并行预处理全部代表帧的 224x224 张量
    let seg_counts: Vec<usize> = batch.iter().map(|p| p.segments.len()).collect();
    let total_segs: usize = seg_counts.iter().sum();
    let mut flat_vit: Vec<Vec<f32>> = if (run_siglip || run_nsfw) && total_segs > 0 {
        let refs: Vec<&image::RgbImage> = batch
            .iter()
            .flat_map(|p| p.segments.iter().map(|s| &s.frame))
            .collect();
        par_map(refs, workers, onnx_analysis::preprocess_vit_224)
    } else {
        Vec::new()
    };

    // 2. 跨视频单锁连跑 SigLIP2
    let mut flat_vecs: Vec<Option<Vec<f32>>> = if run_siglip && !flat_vit.is_empty() {
        let slices: Vec<&[f32]> = flat_vit.iter().map(Vec::as_slice).collect();
        siglip2::embed_images_batch(&slices).unwrap_or_else(|e| {
            eprintln!("[video_analysis] SigLIP2 批量推理失败: {e:#}");
            vec![None; total_segs]
        })
    } else {
        vec![None; total_segs]
    };

    // 3. 逐视频组装分段与 YOLOX 检测，并筛选 Top-3 清晰含人帧用于级联 NSFW 与人脸聚类
    struct PartialVideo {
        p1: VideoPhase1,
        segments: Vec<AnalyzedSegment>,
        mean_embedding: Option<Vec<f32>>,
        obj_summary: String,
        person_candidates: Vec<(usize, image::RgbImage)>,
    }

    let mut partials: Vec<PartialVideo> = Vec::with_capacity(batch.len());
    let mut global_offset = 0usize;
    let mut vec_iter = flat_vecs.drain(..);
    for mut p1 in batch {
        let count = p1.segments.len();
        let segs_in = std::mem::take(&mut p1.segments);
        let ocrs_in = std::mem::take(&mut p1.seg_ocrs);
        let mut segments = Vec::with_capacity(count);
        let mut all_objects: BTreeSet<String> = BTreeSet::new();
        let mut vec_sum: Vec<f32> = Vec::new();
        let mut vec_count = 0usize;
        let mut person_cands: Vec<(usize, f32, image::RgbImage)> = Vec::new();

        for (local_idx, (seg, ocr_text)) in segs_in.into_iter().zip(ocrs_in.into_iter()).enumerate() {
            let embedding = vec_iter.next().flatten();
            let raw_objects: Vec<String> = if run_yolo && !p1.siglip_only {
                onnx_analysis::detect_objects(&seg.frame)
                    .map(|ds| ds.into_iter().map(|d| d.label).collect::<BTreeSet<_>>().into_iter().collect())
                    .unwrap_or_default()
            } else {
                Vec::new()
            };
            let has_person = raw_objects.iter().any(|o| o == "person");
            raw_objects.iter().for_each(|o| { all_objects.insert(o.clone()); });
            let objects: Vec<String> = raw_objects
                .into_iter()
                .map(|o| {
                    let (zh, _) = crate::tag_lexicon::coco_zh_aliases(&o);
                    if zh.is_empty() { o } else { zh.to_string() }
                })
                .collect::<BTreeSet<_>>()
                .into_iter()
                .collect();
            if !p1.siglip_only && (run_faces || run_nsfw) && (!run_yolo || has_person) {
                person_cands.push((global_offset + local_idx, seg.sharpness_score, seg.frame));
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
            let has_audio = has_audio_overlap(&p1.audio_ranges, seg.start_ms, seg.end_ms);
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
        global_offset += count;
        person_cands.sort_by(|a, b| b.1.total_cmp(&a.1));
        person_cands.truncate(3);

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
        partials.push(PartialVideo {
            p1,
            segments,
            mean_embedding,
            obj_summary,
            person_candidates: person_cands.into_iter().map(|(gi, _, f)| (gi, f)).collect(),
        });
    }

    // 4. 跨视频合并单锁连跑 NSFW（仅含人 Top-3 帧，复用已算好的 224x224 张量）
    let mut nsfw_max_by_video: Vec<Option<f32>> = vec![None; partials.len()];
    if run_nsfw && !flat_vit.is_empty() {
        let mut nsfw_owners: Vec<usize> = Vec::new();
        let mut nsfw_slices: Vec<&[f32]> = Vec::new();
        for (vid_idx, pv) in partials.iter().enumerate() {
            for (gi, _) in &pv.person_candidates {
                if let Some(t) = flat_vit.get(*gi) {
                    nsfw_owners.push(vid_idx);
                    nsfw_slices.push(t.as_slice());
                }
            }
        }
        if !nsfw_slices.is_empty() {
            match crate::onnx_nsfw::classify_nsfw_batch(&nsfw_slices) {
                Ok(probs) => {
                    for (vid_idx, p_opt) in nsfw_owners.into_iter().zip(probs) {
                        if let Some(p) = p_opt {
                            nsfw_max_by_video[vid_idx] = Some(
                                nsfw_max_by_video[vid_idx].map_or(p, |cur| cur.max(p)),
                            );
                        }
                    }
                }
                Err(e) => eprintln!("[video_analysis] NSFW 批量推理失败: {e:#}"),
            }
        }
    }
    flat_vit.clear();
    flat_vit.shrink_to_fit();

    // 5. 对筛选出的含人代表帧提取人脸并按同视频内余弦 >= 0.55 去重保留最佳代表脸
    partials
        .into_iter()
        .zip(nsfw_max_by_video)
        .map(|(pv, max_nsfw_prob)| {
            let mut raw_faces: Vec<onnx_analysis::FaceEmbedding> = Vec::new();
            if run_faces && !pv.person_candidates.is_empty() {
                for (_, frame) in pv.person_candidates {
                    if let Ok(found) = onnx_analysis::detect_faces_in_image(&frame) {
                        raw_faces.extend(found);
                    }
                }
            }
            raw_faces.sort_by(|a, b| b.quality_score.total_cmp(&a.quality_score));
            let mut faces: Vec<onnx_analysis::FaceEmbedding> = Vec::new();
            for face in raw_faces {
                let dup = faces.iter().any(|kept| {
                    crate::face_model::dot_normalized(&kept.embedding, &face.embedding).unwrap_or(0.0) >= 0.55
                });
                if !dup {
                    faces.push(face);
                    if faces.len() >= 6 {
                        break;
                    }
                }
            }
            AnalyzedVideo {
                probe: pv.p1.probe,
                sampled_frames: pv.p1.sampled_frames,
                dropped_blurry: pv.p1.dropped_blurry,
                merged_redundant: pv.p1.merged_redundant,
                audio_ranges: pv.p1.audio_ranges,
                segments: pv.segments,
                mean_embedding: pv.mean_embedding,
                summary_ocr: pv.p1.all_ocr.join(" "),
                obj_summary: pv.obj_summary,
                transcript: pv.p1.transcript,
                run_siglip,
                siglip_only: pv.p1.siglip_only,
                max_nsfw_prob,
                faces,
            }
        })
        .collect()
}

impl Engine {
    pub(crate) fn run_video_analysis_batch(&self, library_id: &str, max: usize) -> Result<usize> {
        let (vcap, vver) = CAP_VIDEO_TIMELINE;
        let (scap, sver) = CAP_VIDEO_SIGLIP2;
        let use_semantic = siglip2::vision_available();
        let pending = self.with_read_conn(|conn| {
            crate::video_pending::select_batch(conn, library_id, max, use_semantic)
        })?;
        if pending.is_empty() {
            return Ok(0);
        }
        let done_timeline: std::collections::HashSet<String> = if use_semantic {
            let ids_json = serde_json::to_string(
                &pending.iter().map(|v| v.asset_id.as_str()).collect::<Vec<_>>(),
            )?;
            self.with_read_conn(|conn| {
                let mut stmt = conn.prepare_cached(
                    "SELECT asset_id FROM analysis_capability_state
                     WHERE capability = ?1 AND model_version = ?2 AND status = 'done'
                       AND asset_id IN (SELECT value FROM json_each(?3))",
                )?;
                let rows = stmt
                    .query_map(rusqlite::params![vcap, vver, ids_json], |r| r.get::<_, String>(0))?
                    .collect::<rusqlite::Result<std::collections::HashSet<_>>>()?;
                Ok(rows)
            })
            .unwrap_or_default()
        } else {
            std::collections::HashSet::new()
        };
        if siglip2::text_available() {
            let _ = self.load_or_build_lexicon();
        }
        let workers = crate::model_lifecycle::runtime_performance_config()
            .worker_concurrency
            .clamp(1, 4);
        // 批内 2 路并发执行 Phase 1（若仅补跑 SigLIP2 则跳过耗时的音频/ASR/OCR），避免打爆 VideoToolbox 硬件会话
        let unloaded_for_vision = AtomicBool::new(false);
        let p1_workers = workers.min(2).min(pending.len());
        let phase1 = par_map(pending, p1_workers, |video| {
            let siglip_only = done_timeline.contains(&video.asset_id);
            video.try_copies(|path| extract_video_phase1(path, &unloaded_for_vision, siglip_only))
        });

        let mut ok_ids: Vec<String> = Vec::with_capacity(phase1.len());
        let mut ok_p1: Vec<VideoPhase1> = Vec::with_capacity(phase1.len());
        let mut failed_ids: Vec<String> = Vec::new();
        for (aid, res) in phase1 {
            match res {
                Some(v) => {
                    ok_ids.push(aid);
                    ok_p1.push(v);
                }
                None => failed_ids.push(aid),
            }
        }
        let ok_analyzed = analyze_video_batch_phase2(ok_p1, workers);

        let mut processed = 0;
        let mut any_new_faces = false;
        let mut db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        let tx = db.tx()?;
        let now = Database::now();
        let mut face_models = None;
        for (asset_id, data) in ok_ids.into_iter().zip(ok_analyzed) {
            // 离锁分析期间资产可能被卸载或删除，落盘前校验防止 FK 787
            if !crate::scheduler::asset_is_active(&tx, &asset_id)? {
                continue;
            }
            if !data.faces.is_empty() {
                any_new_faces = true;
            }
            persist_analyzed_video_with_faces(&tx, library_id, &asset_id, &data, &mut face_models, &now)?;
            processed += 1;
        }
        for asset_id in failed_ids {
            if !crate::scheduler::asset_is_active(&tx, &asset_id)? {
                continue;
            }
            let timeline_failed =
                crate::scheduler_writers::mark_cap_transient_or_failed(&tx, &asset_id, (vcap, vver), &now)?;
            if siglip2::vision_available() {
                let sem_failed =
                    crate::scheduler_writers::mark_cap_transient_or_failed(&tx, &asset_id, (scap, sver), &now)?;
                advance_job(&tx, library_id, "semantic_embed", sem_failed, &now)?;
            }
            advance_job(&tx, library_id, "ocr_extract", timeline_failed, &now)?;
            advance_job(&tx, library_id, "ai_provenance", timeline_failed, &now)?;
            processed += 1;
        }
        if any_new_faces {
            let _ = crate::faces::maybe_consolidate_fragmented_identities(&tx, library_id);
        }
        tx.commit()?;
        Ok(processed)
    }
}
