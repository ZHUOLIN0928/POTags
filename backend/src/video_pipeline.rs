use crate::{
    media_quality::{compute_fingerprint, MediaFingerprint},
    video_io::{self, VideoProbe},
};
use anyhow::{ensure, Result};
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

/// 每个候选镜头只保留一个代表帧，最多分析 72 帧，再压缩为 24 段。
pub fn extract_keyframe_segments(path: &Path, probe: &VideoProbe) -> Result<VideoExtraction> {
    extract_with_decoder(probe, |timestamps, on_frame| {
        video_io::extract_frames_streaming(path, timestamps, FRAME_EDGE_PX, on_frame)
    })
}

// 保持原生解码器的流式回调契约，便于用合成画面验证去重和时间边界。
fn extract_with_decoder(
    probe: &VideoProbe,
    decode: impl FnOnce(&[u64], &mut dyn FnMut(usize, RgbImage)) -> Result<usize>,
) -> Result<VideoExtraction> {
    let timestamps = sample_timestamps_ms(probe.duration_ms);
    // 时长未知时仍给首帧一个短区间；已知时长的尾段不得越过片尾。
    let clip_end_ms = if probe.duration_ms == 0 {
        500
    } else {
        probe.duration_ms
    };
    let mut dropped_blurry = 0usize;
    let mut merged_redundant = 0usize;
    let mut segments: Vec<KeyframeSegment> = Vec::new();

    // 单 AVAssetImageGenerator 硬件流式批量抽帧，避免 72 次重复打开视频与重建 VideoToolbox 解码器
    let sampled_frames = decode(&timestamps, &mut |idx, frame| {
        let t_ms = timestamps[idx];
        let next_end = timestamps.get(idx + 1).copied().unwrap_or(clip_end_ms);
        let fp = compute_fingerprint(&frame, None);

        if let Some(last) = segments.last_mut() {
            if is_same_scene(last, &fp, &frame) {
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

    // 元数据可读并不代表视频帧可解码。失败交给调度层处理，不写空的成功时间线。
    ensure!(!segments.is_empty(), "视频解码未返回任何画面");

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

fn is_same_scene(prev: &KeyframeSegment, next: &MediaFingerprint, frame: &RgbImage) -> bool {
    let p_dist = (prev.phash_u64 ^ next.phash_u64).count_ones();
    let d_dist = (prev.dhash_u64 ^ next.dhash_u64).count_ones();
    if p_dist > SCENE_PHASH_MERGE_DIST || d_dist > SCENE_DHASH_MERGE_DIST {
        return false;
    }
    // 两个哈希都基于灰度。只在准备合并时检查大幅色调变化，避免等亮度的换色镜头丢失。
    let (rg, bg) = mean_chroma(&prev.frame);
    let (next_rg, next_bg) = mean_chroma(frame);
    const MAX_CHROMA_DELTA: i32 = 96;
    (rg - next_rg).abs().max((bg - next_bg).abs()) <= MAX_CHROMA_DELTA
}

// 每个通道差的范围为 -255..255；只采样均匀网格，不扫描整帧，灰阶曝光变化相互抵消。
fn mean_chroma(frame: &RgbImage) -> (i32, i32) {
    const GRID: u32 = 15;
    let (mut rg, mut bg) = (0, 0);
    for y in 0..GRID {
        for x in 0..GRID {
            let [r, g, b] = frame
                .get_pixel(
                    (2 * x + 1) * frame.width() / (2 * GRID),
                    (2 * y + 1) * frame.height() / (2 * GRID),
                )
                .0;
            rg += i32::from(r) - i32::from(g);
            bg += i32::from(b) - i32::from(g);
        }
    }
    (rg / (GRID * GRID) as i32, bg / (GRID * GRID) as i32)
}

fn compact_segments(segments: Vec<KeyframeSegment>, limit: usize) -> Vec<KeyframeSegment> {
    let count = segments.len();
    if count <= limit {
        return segments;
    }
    let step = count as f64 / limit as f64;
    let mut kept = Vec::with_capacity(limit);
    let mut remaining = segments.into_iter();
    let mut cursor = 0usize;
    for i in 0..limit {
        let end = (((i + 1) as f64 * step).round() as usize).clamp(cursor + 1, count);
        // 消费每一组，直接移交最清晰帧的 RGB 缓冲区，不再额外复制最多 24 张画面。
        let bucket = &remaining.as_slice()[..end - cursor];
        let seg_start = bucket[0].start_ms;
        let seg_end = bucket[bucket.len() - 1].end_ms;
        let mut chosen = remaining
            .by_ref()
            .take(end - cursor)
            .max_by(|a, b| a.sharpness_score.total_cmp(&b.sharpness_score))
            .expect("nonempty keyframe bucket");
        chosen.start_ms = seg_start;
        chosen.end_ms = seg_end;
        kept.push(chosen);
        cursor = end;
    }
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

    fn probe(duration_ms: u64) -> VideoProbe {
        VideoProbe {
            duration_ms,
            width: 60,
            height: 60,
            fps: 30.0,
            has_audio: false,
        }
    }

    #[test]
    fn no_frames_is_a_failure_and_decoder_errors_are_preserved() {
        let probe = probe(1_000);
        assert!(extract_with_decoder(&probe, |_, _| Ok(0)).is_err());
        let err =
            extract_with_decoder(&probe, |_, _| anyhow::bail!("decoder offline")).unwrap_err();
        assert_eq!(err.to_string(), "decoder offline");
    }

    #[test]
    fn preserve_equal_luma_color_cut_but_merge_duplicate_and_bound_tail() {
        // 相同灰度棋盘，只更换背景色。仅用 pHash+dHash 会合并两幕。
        let scene = |color| {
            RgbImage::from_fn(60, 60, |x, y| {
                if (x / 6 + y / 6) % 2 == 0 {
                    image::Rgb([220; 3])
                } else {
                    image::Rgb(color)
                }
            })
        };
        let red = scene([255, 0, 0]);
        let green = scene([0, 76, 0]);
        assert_eq!(
            image::imageops::grayscale(&red),
            image::imageops::grayscale(&green)
        );
        let out = extract_with_decoder(&probe(2_400), |times, emit| {
            assert_eq!(times, &[250, 1250, 2250]);
            emit(0, red.clone());
            emit(1, red);
            emit(2, green);
            Ok(3)
        })
        .unwrap();
        assert_eq!((out.sampled_frames, out.merged_redundant), (3, 1));
        assert_eq!(out.segments.len(), 2);
        assert_eq!(out.segments[0].end_ms, 2_250);
        assert_eq!(out.segments[1].keyframe_ms, 2_250);
        assert_eq!(out.segments[1].end_ms, 2_400);
    }

    #[test]
    fn partial_decode_uses_original_time_index_and_short_clips_stay_in_bounds() {
        for (duration_ms, idx, expected) in [(100, 0, 0), (1_300, 1, 1_250)] {
            let out = extract_with_decoder(&probe(duration_ms), |_, emit| {
                emit(idx, RgbImage::new(60, 60));
                Ok(1)
            })
            .unwrap();
            assert_eq!(out.sampled_frames, 1);
            assert_eq!(out.segments[0].start_ms, expected);
            assert_eq!(out.segments[0].end_ms, duration_ms);
        }
    }

    #[test]
    fn compaction_moves_selected_pixels_and_preserves_order_and_ties() {
        for count in 25..=MAX_CANDIDATE_FRAMES {
            let segments: Vec<_> = (0..count as u64)
                .map(|i| KeyframeSegment {
                    start_ms: i,
                    end_ms: i + 1,
                    keyframe_ms: i,
                    sharpness_score: if i % 3 == 2 { 0.0 } else { 1.0 },
                    is_blurry: false,
                    phash_u64: 0,
                    dhash_u64: 0,
                    frame: RgbImage::new(2, 2),
                })
                .collect();
            let buffers: Vec<_> = segments.iter().map(|s| s.frame.as_ptr()).collect();
            let kept = compact_segments(segments, MAX_KEPT_SEGMENTS);
            assert_eq!(kept.len(), MAX_KEPT_SEGMENTS);
            let mut start = 0;
            for s in kept {
                assert_eq!(s.start_ms, start);
                let best = (start..s.end_ms).max_by_key(|i| i % 3 != 2).unwrap();
                assert_eq!(s.keyframe_ms, best);
                assert_eq!(s.frame.as_ptr(), buffers[best as usize]);
                start = s.end_ms;
            }
            assert_eq!(start, count as u64);
        }
    }
}
