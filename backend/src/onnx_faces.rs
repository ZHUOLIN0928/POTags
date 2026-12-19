use crate::model_lifecycle::ModelSlot;
use crate::onnx_analysis::{load_coreml_session, model_path, planar_tensor};
use crate::pixels::{original_dimensions, read_rgb_crops};
use anyhow::{anyhow, ensure, Result};
use image::{imageops::FilterType, Rgb, RgbImage};
use ort::{session::Session, value::Tensor};
use std::{collections::HashMap, path::Path, time::Duration};

const YUNET_MODEL_FILE: &str = "face_detection_yunet_2023mar.onnx";
const SFACE_MODEL_FILE: &str = "face_recognition_sface_2021dec.onnx";
const YUNET_INPUT_SIZE: u32 = 640;

#[derive(Debug, Clone)]
pub struct FaceEmbedding {
    pub confidence: f32,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
    pub embedding: Vec<f32>,
    /// 综合人脸质量分 [0.0, 1.0]（融合检测置信度、瞳距、姿态对称度与对齐后清晰度）
    pub quality_score: f32,
}

struct FaceModels {
    detector: Session,
    detector_input: String,
    embedder: Session,
    embedder_input: String,
}

struct DetectedYuNetFace {
    confidence: f32,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    landmarks: [(f32, f32); 5],
}

#[derive(Clone, Copy)]
struct LetterboxInfo {
    scale: f32,
    pad_x: f32,
    pad_y: f32,
}

static FACE_MODELS: ModelSlot<FaceModels> = ModelSlot::new();

pub fn faces_installed() -> bool {
    model_path(YUNET_MODEL_FILE).is_file() && model_path(SFACE_MODEL_FILE).is_file()
}

pub fn faces_available() -> bool {
    crate::model_lifecycle::runtime_performance_config().enable_faces && faces_installed()
}

pub fn is_loaded() -> bool {
    FACE_MODELS.is_loaded()
}

pub fn unload_if_idle(ttl: Duration) -> bool {
    FACE_MODELS.unload_if_idle(ttl)
}

pub fn force_unload() -> bool {
    FACE_MODELS.force_unload()
}

pub fn detect_faces_and_embed(path: &Path, preview: &RgbImage) -> Result<Vec<FaceEmbedding>> {
    run_yunet_sface(Some(path), preview, 0.78)
}

/// 供视频代表帧等内存图像直接执行 YuNet 检测 + 抗混叠 5 点对齐 + SFace 128D 嵌入（零磁盘 I/O）。
pub fn detect_faces_in_image(image: &RgbImage) -> Result<Vec<FaceEmbedding>> {
    run_yunet_sface(None, image, 0.78)
}

fn load_face_models() -> Result<FaceModels> {
    let (detector, detector_input) = load_coreml_session(&model_path(YUNET_MODEL_FILE), "YuNet")?;
    let (embedder, embedder_input) = load_coreml_session(&model_path(SFACE_MODEL_FILE), "SFace")?;
    Ok(FaceModels {
        detector,
        detector_input,
        embedder,
        embedder_input,
    })
}

fn letterbox_640(image: &RgbImage) -> (RgbImage, LetterboxInfo) {
    let (w, h) = image.dimensions();
    let max_dim = w.max(h).max(1) as f32;
    let scale = YUNET_INPUT_SIZE as f32 / max_dim;
    let new_w = ((w as f32 * scale).round() as u32).clamp(1, YUNET_INPUT_SIZE);
    let new_h = ((h as f32 * scale).round() as u32).clamp(1, YUNET_INPUT_SIZE);
    let pad_x = (YUNET_INPUT_SIZE - new_w) / 2;
    let pad_y = (YUNET_INPUT_SIZE - new_h) / 2;
    let mut canvas = RgbImage::from_pixel(YUNET_INPUT_SIZE, YUNET_INPUT_SIZE, Rgb([114, 114, 114]));
    if new_w == w && new_h == h {
        image::imageops::overlay(&mut canvas, image, pad_x as i64, pad_y as i64);
    } else {
        let resized = image::imageops::resize(image, new_w, new_h, FilterType::Triangle);
        image::imageops::overlay(&mut canvas, &resized, pad_x as i64, pad_y as i64);
    }
    (
        canvas,
        LetterboxInfo {
            scale,
            pad_x: pad_x as f32,
            pad_y: pad_y as f32,
        },
    )
}

fn run_yunet_sface(
    path: Option<&Path>,
    image: &RgbImage,
    min_conf: f32,
) -> Result<Vec<FaceEmbedding>> {
    let (det_w, det_h) = image.dimensions();
    // 锁外完成等比 Letterbox 与 BGR 平面张量构造，避免阻塞同批其他工作线程
    let (canvas, lb) = letterbox_640(image);
    let det_input = planar_tensor(&canvas, 640, 640, 0.0, true);
    let detections = FACE_MODELS.with_model(load_face_models, |models| {
        let tensor = Tensor::from_array(([1usize, 3, 640, 640], det_input))?;
        let output_names: Vec<String> = models
            .detector
            .outputs()
            .iter()
            .map(|o| o.name().to_string())
            .collect();
        let outputs = models
            .detector
            .run(ort::inputs![models.detector_input.as_str() => tensor])?;
        let mut output_values = HashMap::<String, Vec<f32>>::new();
        for (index, name) in output_names.iter().enumerate() {
            if let Ok((_, values)) = outputs[index].try_extract_tensor::<f32>() {
                output_values.insert(name.clone(), values.to_vec());
            }
        }
        decode_yunet_detections(&output_values, det_w, det_h, lb, min_conf)
    })?;
    if detections.is_empty() {
        return Ok(Vec::new());
    }

    // 锁外完成原图尺寸读取、高分裁图与防混叠降采样对齐，彻底解放多线程 I/O 与 CPU 并行度
    let (src_w, src_h) = match path {
        Some(p) => original_dimensions(p)?,
        None => (det_w, det_h),
    };
    let (scale_x, scale_y) = (src_w as f32 / det_w as f32, src_h as f32 / det_h as f32);

    struct PendingCrop {
        face: DetectedYuNetFace,
        preview_inter_ocular: f32,
        orig: (f32, f32, f32, f32),
        rect: [u32; 4],
    }

    let mut pending = Vec::with_capacity(detections.len());
    for mut face in detections {
        if !landmarks_sane(&face) {
            continue;
        }
        let [ple, pre, _, _, _] = face.landmarks;
        let preview_inter_ocular = ((pre.0 - ple.0).powi(2) + (pre.1 - ple.1).powi(2)).sqrt();
        face.x *= scale_x;
        face.y *= scale_y;
        face.width *= scale_x;
        face.height *= scale_y;
        face.landmarks
            .iter_mut()
            .for_each(|pt| *pt = (pt.0 * scale_x, pt.1 * scale_y));
        let orig = (face.x, face.y, face.width, face.height);
        let (pad_x, pad_y) = (
            (face.width * 0.28).round() as u32,
            (face.height * 0.28).round() as u32,
        );
        let crop_x = (face.x.max(0.0) as u32).saturating_sub(pad_x);
        let crop_y = (face.y.max(0.0) as u32).saturating_sub(pad_y);
        let crop_r = ((face.x + face.width + pad_x as f32).ceil() as u32).min(src_w);
        let crop_b = ((face.y + face.height + pad_y as f32).ceil() as u32).min(src_h);
        if crop_r <= crop_x || crop_b <= crop_y {
            continue;
        }
        pending.push(PendingCrop {
            face,
            preview_inter_ocular,
            orig,
            rect: [crop_x, crop_y, (crop_r - crop_x).max(1), (crop_b - crop_y).max(1)],
        });
    }
    if pending.is_empty() {
        return Ok(Vec::new());
    }

    let rects: Vec<[u32; 4]> = pending.iter().map(|p| p.rect).collect();
    let crops: Vec<RgbImage> = match path {
        Some(p) => read_rgb_crops(p, &rects)?,
        None => rects
            .iter()
            .map(|&[x, y, w, h]| image::imageops::crop_imm(image, x, y, w, h).to_image())
            .collect(),
    };

    struct AlignedFaceInput {
        confidence: f32,
        orig: (f32, f32, f32, f32),
        quality_score: f32,
        tensor_data: Vec<f32>,
    }

    let mut prepared = Vec::with_capacity(pending.len());
    for (mut item, crop) in pending.into_iter().zip(crops.into_iter()) {
        let [crop_x, crop_y, _, _] = item.rect;
        item.face.x -= crop_x as f32;
        item.face.y -= crop_y as f32;
        item.face
            .landmarks
            .iter_mut()
            .for_each(|pt| *pt = (pt.0 - crop_x as f32, pt.1 - crop_y as f32));

        // 抗混叠预降采样：高像素原图大脸（>256px）先经低通 Triangle 缩至 <=256px 再做 112x112 相似变换，
        // 避免点采样混叠污染 SFace 特征并消除拉普拉斯清晰度虚高。
        let (cw, ch) = crop.dimensions();
        let (align_src, work_face) = if cw.max(ch) > 256 {
            let s = 256.0 / cw.max(ch) as f32;
            let nw = ((cw as f32 * s).round() as u32).clamp(1, 256);
            let nh = ((ch as f32 * s).round() as u32).clamp(1, 256);
            let sx = nw as f32 / cw as f32;
            let sy = nh as f32 / ch as f32;
            let mut scaled_face = item.face;
            scaled_face.x *= sx;
            scaled_face.y *= sy;
            scaled_face.width *= sx;
            scaled_face.height *= sy;
            scaled_face
                .landmarks
                .iter_mut()
                .for_each(|pt| *pt = (pt.0 * sx, pt.1 * sy));
            (
                std::borrow::Cow::Owned(image::imageops::resize(&crop, nw, nh, FilterType::Triangle)),
                scaled_face,
            )
        } else {
            (std::borrow::Cow::Borrowed(&crop), item.face)
        };

        let Ok(aligned) = align_face(&align_src, &work_face) else {
            continue;
        };
        let quality_score = compute_face_quality(&work_face, item.preview_inter_ocular, &aligned);
        // 极低质量/严重模糊残影直接丢弃，防止污染聚类与检索
        if quality_score < 0.20 {
            continue;
        }
        prepared.push(AlignedFaceInput {
            confidence: work_face.confidence,
            orig: item.orig,
            quality_score,
            tensor_data: planar_tensor(&aligned, 112, 112, 0.0, false),
        });
    }
    if prepared.is_empty() {
        return Ok(Vec::new());
    }

    FACE_MODELS.with_model(load_face_models, |models| {
        let mut faces = Vec::with_capacity(prepared.len());
        for item in prepared {
            let tensor = Tensor::from_array(([1usize, 3, 112, 112], item.tensor_data))?;
            let outputs = models
                .embedder
                .run(ort::inputs![models.embedder_input.as_str() => tensor])?;
            let (_, raw) = outputs[0].try_extract_tensor::<f32>()?;
            let mut embedding = raw.to_vec();
            normalize_embedding(&mut embedding)?;
            faces.push(FaceEmbedding {
                confidence: item.confidence,
                x: (item.orig.0 / src_w as f32).clamp(0.0, 1.0),
                y: (item.orig.1 / src_h as f32).clamp(0.0, 1.0),
                width: (item.orig.2 / src_w as f32).clamp(0.0, 1.0),
                height: (item.orig.3 / src_h as f32).clamp(0.0, 1.0),
                embedding,
                quality_score: item.quality_score,
            });
        }
        Ok(faces)
    })
}

fn landmarks_sane(face: &DetectedYuNetFace) -> bool {
    let (min_x, max_x) = (face.x - 0.1 * face.width, face.x + 1.1 * face.width);
    let (min_y, max_y) = (face.y - 0.1 * face.height, face.y + 1.1 * face.height);
    if !face.landmarks.iter().all(|&(lx, ly)| {
        lx.is_finite() && ly.is_finite() && (min_x..=max_x).contains(&lx) && (min_y..=max_y).contains(&ly)
    }) {
        return false;
    }
    let [le, re, nose, lm, rm] = face.landmarks;
    let (eye_dx, eye_dy) = (re.0 - le.0, re.1 - le.1);
    let inter_ocular = (eye_dx * eye_dx + eye_dy * eye_dy).sqrt();
    if !inter_ocular.is_finite() || inter_ocular < 10.0 || inter_ocular < 0.18 * face.width {
        return false;
    }
    if eye_dx < -inter_ocular * 0.25 {
        return false;
    }
    let (eye_mid_y, mouth_mid_y) = ((le.1 + re.1) * 0.5, (lm.1 + rm.1) * 0.5);
    nose.1 > eye_mid_y && mouth_mid_y > nose.1 && mouth_mid_y > eye_mid_y + inter_ocular * 0.15
}

fn compute_face_quality(face: &DetectedYuNetFace, preview_inter_ocular: f32, aligned: &RgbImage) -> f32 {
    let [le, re, nose, lm, rm] = face.landmarks;
    let inter_ocular = ((re.0 - le.0).powi(2) + (re.1 - le.1).powi(2)).sqrt();
    // 尺寸分统一基于 640px 预览空间瞳距评估，避免 48MP 原图微小人脸虚高打满 1.0
    let size_score = ((preview_inter_ocular - 12.0) / 56.0).clamp(0.0, 1.0);

    // 偏航角对称性估计：将鼻尖投影到两眼归一化轴向量上，旋转倾斜下仍保持对称度量
    let (ux, uy) = if inter_ocular > 1.0 {
        ((re.0 - le.0) / inter_ocular, (re.1 - le.1) / inter_ocular)
    } else {
        (1.0, 0.0)
    };
    let proj = (nose.0 - le.0) * ux + (nose.1 - le.1) * uy;
    let nose_rel = (proj / inter_ocular.max(1.0)).clamp(-0.5, 1.5);
    let yaw_asym = (nose_rel - 0.5).abs();
    let yaw_score = (1.0 - (yaw_asym / 0.55)).clamp(0.0, 1.0);

    // 嘴角与双眼滚转角一致性（保留水平方向符号，避免倒置/反序角被误判为 0 滚转）
    let roll_rad = (re.1 - le.1).atan2(re.0 - le.0).abs();
    let roll_score = (1.0 - (roll_rad / 0.85)).clamp(0.0, 1.0);
    let mouth_w = ((rm.0 - lm.0).powi(2) + (rm.1 - lm.1).powi(2)).sqrt();
    let geom_score = (mouth_w / inter_ocular.max(1.0)).clamp(0.3, 1.5);
    let geom_norm = (1.0 - (geom_score - 0.85).abs()).clamp(0.2, 1.0);

    // 112x112 对齐脸中心区域（避开黑边）拉普拉斯清晰度
    let sharp = aligned_laplacian_sharpness(aligned);
    let sharp_score = (sharp / 180.0).clamp(0.0, 1.0);
    let conf_score = ((face.confidence - 0.78) / 0.22).clamp(0.0, 1.0);

    (0.28 * size_score
        + 0.24 * yaw_score
        + 0.24 * sharp_score
        + 0.14 * conf_score
        + 0.10 * (roll_score * geom_norm))
        .clamp(0.0, 1.0)
}

fn aligned_laplacian_sharpness(img: &RgbImage) -> f32 {
    let (w, h) = img.dimensions();
    if w < 32 || h < 32 {
        return 0.0;
    }
    let luma = |x: u32, y: u32| -> f32 {
        let p = img.get_pixel(x, y).0;
        0.299 * p[0] as f32 + 0.587 * p[1] as f32 + 0.114 * p[2] as f32
    };
    let (mut sum, mut sum_sq, mut n) = (0.0f64, 0.0f64, 0.0f64);
    for y in (18..h.saturating_sub(14)).step_by(2) {
        for x in (18..w.saturating_sub(18)).step_by(2) {
            let lap = (4.0 * luma(x, y)
                - luma(x - 1, y)
                - luma(x + 1, y)
                - luma(x, y - 1)
                - luma(x, y + 1)) as f64;
            sum += lap;
            sum_sq += lap * lap;
            n += 1.0;
        }
    }
    if n <= 1.0 {
        return 0.0;
    }
    let mean = sum / n;
    (sum_sq / n - mean * mean).max(0.0).sqrt() as f32 * 4.0
}

fn decode_yunet_detections(
    outputs: &HashMap<String, Vec<f32>>,
    det_w: u32,
    det_h: u32,
    lb: LetterboxInfo,
    min_conf: f32,
) -> Result<Vec<DetectedYuNetFace>> {
    let mut detections = Vec::new();
    for stride in [8usize, 16, 32] {
        let (grid, step) = (640 / stride, stride as f32);
        let classes = required_output(outputs, &format!("cls_{stride}"))?;
        let objects = required_output(outputs, &format!("obj_{stride}"))?;
        let boxes = required_output(outputs, &format!("bbox_{stride}"))?;
        let kps = required_output(outputs, &format!("kps_{stride}"))?;
        let cells = grid * grid;
        ensure!(
            classes.len() == cells
                && objects.len() == cells
                && boxes.len() == cells * 4
                && kps.len() == cells * 10,
            "YuNet 输出维度错误"
        );

        for i in 0..cells {
            let confidence = (classes[i].clamp(0.0, 1.0) * objects[i].clamp(0.0, 1.0)).sqrt();
            if !confidence.is_finite() || confidence < min_conf {
                continue;
            }
            let (col, row) = ((i % grid) as f32, (i / grid) as f32);
            let (cx, cy) = ((col + boxes[i * 4]) * step, (row + boxes[i * 4 + 1]) * step);
            let (w, h) = (boxes[i * 4 + 2].exp() * step, boxes[i * 4 + 3].exp() * step);
            if ![cx, cy, w, h].iter().all(|v| v.is_finite()) {
                continue;
            }
            let x0 = ((cx - w / 2.0 - lb.pad_x) / lb.scale).clamp(0.0, det_w as f32);
            let y0 = ((cy - h / 2.0 - lb.pad_y) / lb.scale).clamp(0.0, det_h as f32);
            let face_w = (w / lb.scale).min(det_w as f32 - x0);
            let face_h = (h / lb.scale).min(det_h as f32 - y0);
            if face_w < 24.0 || face_h < 24.0 || !(0.60..=1.45).contains(&(face_w / face_h.max(1.0))) {
                continue;
            }
            let mut landmarks = [(0.0, 0.0); 5];
            for (k, point) in landmarks.iter_mut().enumerate() {
                let px = (kps[i * 10 + k * 2] + col) * step;
                let py = (kps[i * 10 + k * 2 + 1] + row) * step;
                *point = (
                    ((px - lb.pad_x) / lb.scale).clamp(0.0, det_w as f32),
                    ((py - lb.pad_y) / lb.scale).clamp(0.0, det_h as f32),
                );
            }
            detections.push(DetectedYuNetFace {
                confidence,
                x: x0,
                y: y0,
                width: face_w,
                height: face_h,
                landmarks,
            });
        }
    }
    Ok(suppress_faces(detections))
}

fn required_output<'a>(outputs: &'a HashMap<String, Vec<f32>>, name: &str) -> Result<&'a [f32]> {
    outputs
        .get(name)
        .map(Vec::as_slice)
        .ok_or_else(|| anyhow!("YuNet 缺少输出 {name}"))
}

fn suppress_faces(mut faces: Vec<DetectedYuNetFace>) -> Vec<DetectedYuNetFace> {
    faces.sort_by(|l, r| r.confidence.total_cmp(&l.confidence));
    let mut kept: Vec<DetectedYuNetFace> = Vec::new();
    'candidate: for face in faces {
        for existing in &kept {
            let iw = ((face.x + face.width).min(existing.x + existing.width) - face.x.max(existing.x)).max(0.0);
            let ih = ((face.y + face.height).min(existing.y + existing.height) - face.y.max(existing.y)).max(0.0);
            let union = face.width * face.height + existing.width * existing.height - iw * ih;
            if union > 0.0 && (iw * ih) / union > 0.3 {
                continue 'candidate;
            }
        }
        kept.push(face);
    }
    kept
}

fn align_face(image: &RgbImage, face: &DetectedYuNetFace) -> Result<RgbImage> {
    let target = [
        (38.2946f32, 51.6963f32),
        (73.5318, 51.5014),
        (56.0252, 71.7366),
        (41.5493, 92.3655),
        (70.7299, 92.2041),
    ];
    let (src_c, dst_c) = (mean_point(&face.landmarks), mean_point(&target));
    let (mut denom, mut real, mut imag) = (0.0, 0.0, 0.0);
    for (src, dst) in face.landmarks.iter().zip(target) {
        let (sx, sy, dx, dy) = (
            src.0 - src_c.0,
            src.1 - src_c.1,
            dst.0 - dst_c.0,
            dst.1 - dst_c.1,
        );
        denom += sx * sx + sy * sy;
        real += dx * sx + dy * sy;
        imag += dy * sx - dx * sy;
    }
    ensure!(denom > f32::EPSILON, "YuNet 人脸关键点无法对齐");
    let (a, b) = (real / denom, imag / denom);
    let (tx, ty) = (
        dst_c.0 - a * src_c.0 + b * src_c.1,
        dst_c.1 - b * src_c.0 - a * src_c.1,
    );
    let det = a * a + b * b;
    ensure!(det > f32::EPSILON, "SFace 对齐变换无效");

    let mut aligned = RgbImage::new(112, 112);
    for y in 0..112 {
        for x in 0..112 {
            let (dx, dy) = (x as f32 - tx, y as f32 - ty);
            *aligned.get_pixel_mut(x, y) =
                sample_rgb(image, (a * dx + b * dy) / det, (-b * dx + a * dy) / det);
        }
    }
    Ok(aligned)
}

fn mean_point(points: &[(f32, f32); 5]) -> (f32, f32) {
    let sum = points.iter().fold((0.0, 0.0), |acc, p| (acc.0 + p.0, acc.1 + p.1));
    (sum.0 / 5.0, sum.1 / 5.0)
}

fn sample_rgb(image: &RgbImage, x: f32, y: f32) -> Rgb<u8> {
    let (width, height) = image.dimensions();
    if x < 0.0 || y < 0.0 || x >= width.saturating_sub(1) as f32 || y >= height.saturating_sub(1) as f32 {
        return Rgb([0, 0, 0]);
    }
    let (x0, y0) = (x.floor() as u32, y.floor() as u32);
    let (x1, y1) = ((x0 + 1).min(width - 1), (y0 + 1).min(height - 1));
    let (wx, wy) = (x - x0 as f32, y - y0 as f32);
    let pts = [
        image.get_pixel(x0, y0),
        image.get_pixel(x1, y0),
        image.get_pixel(x0, y1),
        image.get_pixel(x1, y1),
    ];
    let mut rgb = [0; 3];
    for c in 0..3 {
        let top = pts[0][c] as f32 * (1.0 - wx) + pts[1][c] as f32 * wx;
        let bottom = pts[2][c] as f32 * (1.0 - wx) + pts[3][c] as f32 * wx;
        rgb[c] = (top * (1.0 - wy) + bottom * wy).round().clamp(0.0, 255.0) as u8;
    }
    Rgb(rgb)
}

fn normalize_embedding(embedding: &mut [f32]) -> Result<()> {
    let norm = embedding.iter().map(|v| v * v).sum::<f32>().sqrt();
    ensure!(norm > f32::EPSILON && norm.is_finite(), "人脸 embedding 无效");
    for value in embedding {
        *value /= norm;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_face(landmarks: [(f32, f32); 5]) -> DetectedYuNetFace {
        DetectedYuNetFace { confidence: 0.9, x: 100.0, y: 100.0, width: 80.0, height: 100.0, landmarks }
    }

    #[test]
    fn landmarks_sane_validates_geometry_and_bounds() {
        assert!(landmarks_sane(&sample_face([(122.0, 132.0), (156.0, 132.0), (139.0, 152.0), (126.0, 174.0), (152.0, 174.0)])));
        assert!(!landmarks_sane(&sample_face([(50.0, 132.0), (156.0, 132.0), (139.0, 152.0), (126.0, 174.0), (152.0, 174.0)])));
        assert!(!landmarks_sane(&sample_face([(134.0, 132.0), (146.0, 132.0), (140.0, 152.0), (126.0, 174.0), (152.0, 174.0)])));
        assert!(!landmarks_sane(&sample_face([(122.0, 155.0), (156.0, 155.0), (139.0, 145.0), (126.0, 174.0), (152.0, 174.0)])));
    }
}
