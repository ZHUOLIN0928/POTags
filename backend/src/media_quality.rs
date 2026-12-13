use anyhow::Result;
use image::{imageops::FilterType, DynamicImage, RgbImage};
use image_hasher::{HashAlg, HasherConfig};
use rusqlite::{params, Transaction};
use serde_json::json;

const PEAK_BLUR_HARD_THRESHOLD: f32 = 68.0;
const PEAK_BLUR_SOFT_THRESHOLD: f32 = 145.0;
const EDGE_CRISPNESS_FLOOR: f32 = 0.70;
const ANALYSIS_MAX_EDGE: u32 = 640;

#[derive(Debug, Clone)]
pub struct MediaFingerprint {
    pub phash_u64: u64,
    pub dhash_u64: u64,
    pub sharpness_score: f32,
    pub exposure_score: f32,
    pub aesthetic_score: Option<f32>,
    pub is_utility: bool,
    pub overall_score: f32,
    pub is_blurry: bool,
    pub is_low_quality: bool,
    pub blur_reason: &'static str,
}

/// 复用 `image_hasher` 计算 DCT pHash + DoubleGradient dHash，并采用 6×6 分块对焦面峰值锐度
/// 与边缘锐利比（防大光圈虚化/暗调质感大片误杀、防手抖微糊漏检），融合 Apple 原生美学分。
pub fn compute_fingerprint(
    preview: &RgbImage,
    aesthetic: Option<(f32, bool)>,
) -> MediaFingerprint {
    let gray = image::imageops::grayscale(preview);
    let (sharpness_score, peak_crispness, exposure_score, exposure_flag) =
        analyze_sharpness_and_exposure(&gray);
    let dyn_img = DynamicImage::ImageLuma8(gray);
    let phasher = HasherConfig::new()
        .hash_alg(HashAlg::Mean)
        .preproc_dct()
        .hash_size(8, 8)
        .to_hasher();
    let dhasher = HasherConfig::new()
        .hash_alg(HashAlg::DoubleGradient)
        .hash_size(8, 8)
        .to_hasher();

    let phash_u64 = hash_bytes_to_u64(phasher.hash_image(&dyn_img).as_bytes());
    let dhash_u64 = hash_bytes_to_u64(dhasher.hash_image(&dyn_img).as_bytes());

    let (aesthetic_score, is_utility) = match aesthetic {
        Some((score, util)) => (Some(score), util),
        None => (None, false),
    };

    let norm_sharp = (sharpness_score / 320.0).clamp(0.0, 1.0);
    let norm_aes = aesthetic_score
        .map(|s| ((s + 1.0) * 0.5).clamp(0.0, 1.0))
        .unwrap_or(0.5);
    let overall_score = (norm_sharp * 0.50 + exposure_score * 0.25 + norm_aes * 0.25).clamp(0.0, 1.0);

    let high_aesthetic_bokeh = aesthetic_score.is_some_and(|s| s >= 0.35)
        && sharpness_score >= 45.0
        && peak_crispness >= 0.62;
    let is_defocus_or_shake = !high_aesthetic_bokeh
        && (sharpness_score < PEAK_BLUR_HARD_THRESHOLD
            || (sharpness_score < PEAK_BLUR_SOFT_THRESHOLD && peak_crispness < EDGE_CRISPNESS_FLOOR));

    let (is_blurry, blur_reason) = if is_defocus_or_shake {
        (true, "motion_or_defocus")
    } else if exposure_flag == "underexposed" {
        (true, "underexposed")
    } else if exposure_flag == "overexposed" {
        (true, "overexposed")
    } else {
        (false, "none")
    };
    let is_low_quality = is_blurry || (overall_score < 0.25 && !is_utility && sharpness_score < 95.0);

    MediaFingerprint {
        phash_u64,
        dhash_u64,
        sharpness_score,
        exposure_score,
        aesthetic_score,
        is_utility,
        overall_score,
        is_blurry,
        is_low_quality,
        blur_reason,
    }
}

pub fn persist_fingerprint_and_cluster(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    fp: &MediaFingerprint,
    now: &str,
) -> Result<()> {
    tx.execute(
        "INSERT OR REPLACE INTO analysis_media_fingerprints(
            asset_id, library_id, phash_u64, dhash_u64, sharpness_score,
            exposure_score, aesthetic_score, is_blurry, updated_at
         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
        params![
            asset_id,
            library_id,
            fp.phash_u64 as i64,
            fp.dhash_u64 as i64,
            fp.sharpness_score as f64,
            fp.exposure_score as f64,
            fp.aesthetic_score.map(|v| v as f64),
            i64::from(fp.is_blurry),
            now,
        ],
    )?;

    let quality_summary = if fp.is_blurry {
        format!("画面模糊或曝光异常 (锐度 {:.1})", fp.sharpness_score)
    } else {
        format!("画质清晰 (锐度 {:.1})", fp.sharpness_score)
    };
    let quality_payload = json!({
        "sharpness_score": (fp.sharpness_score * 10.0).round() / 10.0,
        "exposure_score": (fp.exposure_score * 100.0).round() / 100.0,
        "overall_score": (fp.overall_score * 100.0).round() / 100.0,
        "is_blurry": fp.is_blurry,
        "is_low_quality": fp.is_low_quality,
        "blur_reason": fp.blur_reason,
    });
    tx.execute(
        "INSERT OR REPLACE INTO asset_signals(
            signal_id, asset_id, signal_type, extractor_name, extractor_version,
            confidence, text_summary, payload_json, created_at, updated_at
         ) VALUES(?1, ?2, 'quality_score', 'potags_quality', '1', ?3, ?4, ?5, ?6, ?6)",
        params![
            format!("signal-{asset_id}-quality"),
            asset_id,
            fp.overall_score as f64,
            quality_summary,
            quality_payload.to_string(),
            now,
        ],
    )?;

    if let Some(aes) = fp.aesthetic_score {
        let aes_payload = json!({
            "overall_score": (aes * 1000.0).round() / 1000.0,
            "is_utility": fp.is_utility
        });
        tx.execute(
            "INSERT OR REPLACE INTO asset_signals(
                signal_id, asset_id, signal_type, extractor_name, extractor_version,
                confidence, text_summary, payload_json, created_at, updated_at
             ) VALUES(?1, ?2, 'aesthetic_score', 'apple_vision_aesthetics', '1', ?3, ?4, ?5, ?6, ?6)",
            params![
                format!("signal-{asset_id}-aesthetics"),
                asset_id,
                ((aes + 1.0) * 0.5).clamp(0.0, 1.0) as f64,
                format!("美学评分 {:.2}", aes),
                aes_payload.to_string(),
                now,
            ],
        )?;
    }

    crate::media_dedup::recompute_duplicate_groups(tx, library_id, asset_id, fp, now)
}

fn hash_bytes_to_u64(bytes: &[u8]) -> u64 {
    let mut buf = [0u8; 8];
    let n = bytes.len().min(8);
    buf[..n].copy_from_slice(&bytes[..n]);
    u64::from_be_bytes(buf)
}

fn analyze_sharpness_and_exposure(gray: &image::GrayImage) -> (f32, f32, f32, &'static str) {
    let (w, h) = gray.dimensions();
    let resized_opt = if w.max(h) > ANALYSIS_MAX_EDGE {
        let scale = ANALYSIS_MAX_EDGE as f32 / w.max(h) as f32;
        Some(image::imageops::resize(
            gray,
            ((w as f32 * scale).round() as u32).max(4),
            ((h as f32 * scale).round() as u32).max(4),
            FilterType::Triangle,
        ))
    } else {
        None
    };
    let resized = resized_opt.as_ref().unwrap_or(gray);
    let (rw, rh) = resized.dimensions();
    let buf = resized.as_raw();
    let total = (rw * rh).max(1) as f64;
    let (mut dark, mut bright, mut luma_sum) = (0usize, 0usize, 0f64);
    for &p in buf {
        luma_sum += p as f64;
        if p < 16 {
            dark += 1;
        } else if p > 244 {
            bright += 1;
        }
    }
    let dark_ratio = dark as f64 / total;
    let bright_ratio = bright as f64 / total;
    let mean_luma = luma_sum / total;

    // 6×6 分块计算局部对焦面峰值锐度 + 边缘锐利比（区分“大光圈质感虚化”与“全图手抖失焦”）
    let grid: usize = if rw >= 48 && rh >= 48 { 6 } else { 1 };
    let stride = rw as usize;
    let mut tile_scores: Vec<(f64, f64)> = Vec::with_capacity(grid * grid);
    if rw >= 3 && rh >= 3 {
        let inner_w = rw as usize - 2;
        let inner_h = rh as usize - 2;
        for gy in 0..grid {
            let y0 = 1 + gy * inner_h / grid;
            let y1 = 1 + (gy + 1) * inner_h / grid;
            for gx in 0..grid {
                let x0 = 1 + gx * inner_w / grid;
                let x1 = 1 + (gx + 1) * inner_w / grid;
                if y0 >= y1 || x0 >= x1 {
                    continue;
                }
                let (mut lap_sum, mut lap_sq, mut grad_sum, mut cnt) = (0.0f64, 0.0f64, 0.0f64, 0usize);
                for y in y0..y1 {
                    let row = y * stride;
                    let up = (y - 1) * stride;
                    let dn = (y + 1) * stride;
                    for x in x0..x1 {
                        let c = buf[row + x] as f64;
                        let l = buf[row + x - 1] as f64;
                        let r = buf[row + x + 1] as f64;
                        let u = buf[up + x] as f64;
                        let d = buf[dn + x] as f64;
                        let lap = -4.0 * c + u + d + l + r;
                        lap_sum += lap;
                        lap_sq += lap * lap;
                        grad_sum += ((r - l).abs() + (d - u).abs()) * 0.5;
                        cnt += 1;
                    }
                }
                if cnt > 0 {
                    let mean = lap_sum / cnt as f64;
                    let var = (lap_sq / cnt as f64 - mean * mean).max(0.0);
                    let gmean = grad_sum / cnt as f64;
                    let crisp = var.sqrt() / (gmean * 0.55).max(6.0);
                    tile_scores.push((var, crisp));
                }
            }
        }
    }
    tile_scores.sort_by(|a, b| b.0.total_cmp(&a.0));
    let top_k = (tile_scores.len() / 6).max(1).min(tile_scores.len());
    let (peak_sharp, peak_crisp) = if top_k > 0 {
        let s = tile_scores[..top_k].iter().map(|t| t.0).sum::<f64>() / top_k as f64;
        let c = tile_scores[..top_k].iter().map(|t| t.1).sum::<f64>() / top_k as f64;
        (s as f32, c as f32)
    } else {
        (0.0, 0.0)
    };

    // 仅真正死黑/死白且无清晰主体高光时判曝光废片，避免误伤暗调电影感与夜景摄影
    let exposure_flag = if dark_ratio > 0.93 && mean_luma < 14.0 && peak_sharp < 45.0 {
        "underexposed"
    } else if bright_ratio > 0.93 && mean_luma > 245.0 && peak_sharp < 45.0 {
        "overexposed"
    } else {
        "ok"
    };
    let exposure_score = (1.0 - (dark_ratio.max(bright_ratio) as f32 * 0.80)).clamp(0.05, 1.0);
    (peak_sharp, peak_crisp, exposure_score, exposure_flag)
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::Rgb;

    #[test]
    fn distinguishes_blurry_vs_sharp_and_near_duplicate_images() {
        let mut sharp = RgbImage::new(256, 256);
        for (x, y, p) in sharp.enumerate_pixels_mut() {
            let v = if ((x / 8) + (y / 8)) % 2 == 0 { 230 } else { 25 };
            *p = Rgb([v, v, v]);
        }
        let mut near_dup = sharp.clone();
        for (x, y, p) in near_dup.enumerate_pixels_mut() {
            if x < 12 && y < 12 {
                *p = Rgb([128, 128, 128]);
            }
        }
        let blurry = RgbImage::from_pixel(256, 256, Rgb([120, 120, 120]));

        let fp_sharp = compute_fingerprint(&sharp, None);
        let fp_near = compute_fingerprint(&near_dup, None);
        let fp_blurry = compute_fingerprint(&blurry, None);

        assert!(!fp_sharp.is_blurry);
        assert!(fp_blurry.is_blurry);
        assert!(fp_sharp.sharpness_score > fp_blurry.sharpness_score + 100.0);
        assert!((fp_sharp.phash_u64 ^ fp_near.phash_u64).count_ones() <= crate::media_dedup::PHASH_NEAR_MAX_DIST);

        // 大光圈质感虚化（85% 平滑柔和背景 + 15% 锐利主体焦点）绝不能被误杀为模糊照片
        let mut bokeh = RgbImage::from_pixel(256, 256, Rgb([36, 38, 42]));
        for y in 96..160 {
            for x in 96..160 {
                let v = if ((x / 4) + (y / 4)) % 2 == 0 { 225 } else { 30 };
                bokeh.put_pixel(x, y, Rgb([v, v, v]));
            }
        }
        let fp_bokeh = compute_fingerprint(&bokeh, Some((0.4, false)));
        assert!(!fp_bokeh.is_blurry, "shallow-DOF bokeh with crisp subject must not be flagged blurry: {fp_bokeh:?}");
    }
}
