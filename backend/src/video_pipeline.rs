use crate::{
    media_quality::{compute_fingerprint, MediaFingerprint},
    video_io::{self, VideoProbe},
};
use anyhow::Result;
use image::RgbImage;
use std::path::Path;

const MAX_CANDIDATE_FRAMES: usize = 72;
const MAX_KEPT_SEGMENTS: usize = 24;
const SCENE_PHASH_MERGE_DIST: u32 = 12;
const SCENE_DHASH_MERGE_DIST: u32 = 14;
const FRAME_EDGE_PX: u32 = 512;

#[derive(Debug, Clone)]
pub struct KeyframeSegment {
    pub start_ms: u64,
    pub end_ms: u64,
    pub keyframe_ms: u64,
    pub sharpness_score: f32,
    pub is_blurry: bool,
    pub phash_u64: u64,
    pub dhash_u64: u64,
    pub frame: RgbImage,
}

#[derive(Debug)]
pub struct VideoExtraction {
    pub probe: VideoProbe,
    pub sampled_frames: usize,
    pub dropped_blurry: usize,
    pub merged_redundant: usize,
    pub segments: Vec<KeyframeSegment>,
}

/// 根据视频时长自适应生成稀疏抽样时间戳（严禁 60fps 逐帧暴算，硬上限 72 个候选时间点）。
pub fn sample_timestamps_ms(duration_ms: u64) -> Vec<u64> {
    if duration_ms <= 800 {
        return vec![0];
    }
    let step_ms: u64 = if duration_ms <= 15_000 {
        1_000
    } else if duration_ms <= 60_000 {
        1_500
    } else if duration_ms <= 180_000 {
        2_500
    } else {
        (duration_ms / MAX_CANDIDATE_FRAMES as u64).max(2_500)
    };
    let mut times = Vec::new();
    let mut t = 250u64.min(duration_ms / 4);
    while t < duration_ms && times.len() < MAX_CANDIDATE_FRAMES {
        times.push(t);
        t = t.saturating_add(step_ms);
    }
    if times.is_empty() {
        times.push(0);
    }
    times
}

/// 流式硬件抽帧 + 连续画面 pHash 去冗余合并 + 模糊废帧过滤（内存仅驻留当前段最佳帧，防爆 16GB）。
pub fn extract_keyframe_segments(path: &Path, probe: &VideoProbe) -> Result<VideoExtraction> {
    let timestamps = sample_timestamps_ms(probe.duration_ms);
    let mut sampled_frames = 0usize;
    let mut dropped_blurry = 0usize;
    let mut merged_redundant = 0usize;
    let mut segments: Vec<KeyframeSegment> = Vec::new();

    // 单 AVAssetImageGenerator 硬件流式批量抽帧，避免 72 次重复打开视频与重建 VideoToolbox 解码器
    let _ = video_io::extract_frames_streaming(path, &timestamps, FRAME_EDGE_PX, |idx, frame| {
        let t_ms = timestamps[idx];
        sampled_frames += 1;
        let next_end = timestamps
            .get(idx + 1)
            .copied()
            .unwrap_or(probe.duration_ms.max(t_ms + 500));
        let fp = compute_fingerprint(&frame, None);

        if let Some(last) = segments.last_mut() {
            if is_same_scene(last, &fp) {
                last.end_ms = next_end;
                merged_redundant += 1;
                // 同镜头内始终保留清晰度更高的代表帧，自动淘汰拖影/失焦帧
                if fp.sharpness_score > last.sharpness_score {
                    if last.is_blurry {
                        dropped_blurry += 1;
                    }
                    last.keyframe_ms = t_ms;
                    last.sharpness_score = fp.sharpness_score;
                    last.is_blurry = fp.is_blurry;
                    last.phash_u64 = fp.phash_u64;
                    last.dhash_u64 = fp.dhash_u64;
                    last.frame = frame;
                } else if fp.is_blurry {
                    dropped_blurry += 1;
                }
                return;
            }
        }

        segments.push(KeyframeSegment {
            start_ms: t_ms,
            end_ms: next_end,
            keyframe_ms: t_ms,
            sharpness_score: fp.sharpness_score,
            is_blurry: fp.is_blurry,
            phash_u64: fp.phash_u64,
            dhash_u64: fp.dhash_u64,
            frame,
        });
    })?;

    // 过滤纯模糊过渡废段（保证整段视频至少保留 1 个最清晰代表帧）
    let sharp_exists = segments.iter().any(|s| !s.is_blurry);
    if sharp_exists && segments.len() > 1 {
        let before = segments.len();
        segments.retain(|s| !s.is_blurry);
        dropped_blurry += before.saturating_sub(segments.len());
    }

    // 若极长视频镜头数超过上限，均匀稀疏保留最具代表性的高清晰段
    if segments.len() > MAX_KEPT_SEGMENTS {
        segments = compact_segments(segments, MAX_KEPT_SEGMENTS);
    }

    Ok(VideoExtraction {
        probe: *probe,
        sampled_frames,
        dropped_blurry,
        merged_redundant,
        segments,
    })
}

fn is_same_scene(prev: &KeyframeSegment, next: &MediaFingerprint) -> bool {
    let p_dist = (prev.phash_u64 ^ next.phash_u64).count_ones();
    let d_dist = (prev.dhash_u64 ^ next.dhash_u64).count_ones();
    p_dist <= SCENE_PHASH_MERGE_DIST && d_dist <= SCENE_DHASH_MERGE_DIST
}

fn compact_segments(mut segments: Vec<KeyframeSegment>, limit: usize) -> Vec<KeyframeSegment> {
    if segments.len() <= limit {
        return segments;
    }
    let step = segments.len() as f64 / limit as f64;
    let mut kept = Vec::with_capacity(limit);
    let mut cursor = 0usize;
    for i in 0..limit {
        let start = cursor;
        let end = (((i + 1) as f64 * step).round() as usize).clamp(start + 1, segments.len());
        let best_offset = (start..end)
            .max_by(|&a, &b| {
                segments[a]
                    .sharpness_score
                    .total_cmp(&segments[b].sharpness_score)
            })
            .unwrap_or(start);
        let seg_start = segments[start].start_ms;
        let seg_end = segments[end - 1].end_ms;
        let mut chosen = segments[best_offset].clone();
        chosen.start_ms = seg_start;
        chosen.end_ms = seg_end;
        kept.push(chosen);
        cursor = end;
        if cursor >= segments.len() {
            break;
        }
    }
    segments.clear();
    kept
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn adaptive_sampling_caps_candidates_across_durations() {
        assert_eq!(sample_timestamps_ms(500), vec![0]);
        let s10 = sample_timestamps_ms(10_000);
        assert!(s10.len() >= 8 && s10.len() <= 12);
        let s60 = sample_timestamps_ms(60_000);
        assert!(s60.len() >= 30 && s60.len() <= 45);
        let s600 = sample_timestamps_ms(600_000);
        assert!(s600.len() <= MAX_CANDIDATE_FRAMES);
    }
}
