use crate::model_lifecycle::ModelSlot;
use crate::onnx_analysis::{load_coreml_session, model_path, planar_tensor};
use crate::pixels::{original_dimensions, read_rgb_crop};
use anyhow::{anyhow, ensure, Result};
use image::{imageops::FilterType, RgbImage};
use ort::{session::Session, value::Tensor};
use std::{collections::HashMap, path::Path, time::Duration};

const YUNET_MODEL_FILE: &str = "face_detection_yunet_2023mar.onnx";
const SFACE_MODEL_FILE: &str = "face_recognition_sface_2021dec.onnx";

#[derive(Debug, Clone)]
pub struct FaceEmbedding {
    pub confidence: f32,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
    pub embedding: Vec<f32>,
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

static FACE_MODELS: ModelSlot<FaceModels> = ModelSlot::new();

pub fn faces_available() -> bool {
    model_path(YUNET_MODEL_FILE).is_file() && model_path(SFACE_MODEL_FILE).is_file()
}

pub fn unload_if_idle(ttl: Duration) -> bool {
    FACE_MODELS.unload_if_idle(ttl)
}

pub fn force_unload() -> bool {
    FACE_MODELS.force_unload()
}

pub fn detect_faces_and_embed(path: &Path, preview: &RgbImage) -> Result<Vec<FaceEmbedding>> {
    FACE_MODELS.with_model(load_face_models, |models| {
        run_yunet_sface(models, path, preview, 0.80)
    })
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

fn run_yunet_sface(models: &mut FaceModels, path: &Path, image: &RgbImage, min_conf: f32) -> Result<Vec<FaceEmbedding>> {
    let (det_w, det_h) = image.dimensions();
    let resized = image::imageops::resize(image, 640, 640, FilterType::Triangle);
    let tensor = Tensor::from_array(([1usize, 3, 640, 640], planar_tensor(&resized, 640, 640, 0.0, true)))?;
    let output_names: Vec<String> = models.detector.outputs().iter().map(|o| o.name().to_string()).collect();
    let outputs = models.detector.run(ort::inputs![models.detector_input.as_str() => tensor])?;

    let mut output_values = HashMap::<String, Vec<f32>>::new();
    for (index, name) in output_names.iter().enumerate() {
        if let Ok((_, values)) = outputs[index].try_extract_tensor::<f32>() {
            output_values.insert(name.clone(), values.to_vec());
        }
    }
    let detections = decode_yunet_detections(&output_values, det_w, det_h, min_conf)?;
    if detections.is_empty() {
        return Ok(Vec::new());
    }

    let (src_w, src_h) = original_dimensions(path)?;
    let (scale_x, scale_y) = (src_w as f32 / det_w as f32, src_h as f32 / det_h as f32);
    let mut faces = Vec::with_capacity(detections.len());
    for mut face in detections {
        face.x *= scale_x;
        face.y *= scale_y;
        face.width *= scale_x;
        face.height *= scale_y;
        face.landmarks.iter_mut().for_each(|pt| *pt = (pt.0 * scale_x, pt.1 * scale_y));

        let orig = (face.x, face.y, face.width, face.height);
        let (pad_x, pad_y) = ((face.width * 0.25).round() as u32, (face.height * 0.25).round() as u32);
        let crop_x = (face.x.max(0.0) as u32).saturating_sub(pad_x);
        let crop_y = (face.y.max(0.0) as u32).saturating_sub(pad_y);
        let crop_r = ((face.x + face.width + pad_x as f32).ceil() as u32).min(src_w);
        let crop_b = ((face.y + face.height + pad_y as f32).ceil() as u32).min(src_h);
        if crop_r <= crop_x || crop_b <= crop_y {
            continue;
        }
        let crop = read_rgb_crop(path, crop_x, crop_y, (crop_r - crop_x).max(1), (crop_b - crop_y).max(1))?;
        face.x -= crop_x as f32;
        face.y -= crop_y as f32;
        face.landmarks.iter_mut().for_each(|pt| *pt = (pt.0 - crop_x as f32, pt.1 - crop_y as f32));

        let aligned = align_face(&crop, &face)?;
        let tensor = Tensor::from_array(([1usize, 3, 112, 112], planar_tensor(&aligned, 112, 112, 0.0, false)))?;
        let outputs = models.embedder.run(ort::inputs![models.embedder_input.as_str() => tensor])?;
        let (_, raw) = outputs[0].try_extract_tensor::<f32>()?;
        let mut embedding = raw.to_vec();
        normalize_embedding(&mut embedding)?;
        faces.push(FaceEmbedding {
            confidence: face.confidence,
            x: orig.0 / src_w as f32,
            y: orig.1 / src_h as f32,
            width: orig.2 / src_w as f32,
            height: orig.3 / src_h as f32,
            embedding,
        });
    }
    Ok(faces)
}

fn decode_yunet_detections(outputs: &HashMap<String, Vec<f32>>, det_w: u32, det_h: u32, min_conf: f32) -> Result<Vec<DetectedYuNetFace>> {
    let mut detections = Vec::new();
    for stride in [8usize, 16, 32] {
        let (grid, step) = (640 / stride, stride as f32);
        let classes = required_output(outputs, &format!("cls_{stride}"))?;
        let objects = required_output(outputs, &format!("obj_{stride}"))?;
        let boxes = required_output(outputs, &format!("bbox_{stride}"))?;
        let kps = required_output(outputs, &format!("kps_{stride}"))?;
        let cells = grid * grid;
        ensure!(classes.len() == cells && objects.len() == cells && boxes.len() == cells * 4 && kps.len() == cells * 10, "YuNet 输出维度错误");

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
            let (face_w, face_h) = (w * det_w as f32 / 640.0, h * det_h as f32 / 640.0);
            if face_w < 20.0 || face_h < 20.0 || !(0.65..=1.45).contains(&(face_w / face_h.max(1.0))) {
                continue;
            }
            let mut landmarks = [(0.0, 0.0); 5];
            for (k, point) in landmarks.iter_mut().enumerate() {
                let px = (kps[i * 10 + k * 2] + col) * step;
                let py = (kps[i * 10 + k * 2 + 1] + row) * step;
                *point = (px * det_w as f32 / 640.0, py * det_h as f32 / 640.0);
            }
            detections.push(DetectedYuNetFace {
                confidence,
                x: (cx - w / 2.0) * det_w as f32 / 640.0,
                y: (cy - h / 2.0) * det_h as f32 / 640.0,
                width: face_w,
                height: face_h,
                landmarks,
            });
        }
    }
    Ok(suppress_faces(detections))
}

fn required_output<'a>(outputs: &'a HashMap<String, Vec<f32>>, name: &str) -> Result<&'a [f32]> {
    outputs.get(name).map(Vec::as_slice).ok_or_else(|| anyhow!("YuNet 缺少输出 {name}"))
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
    let target = [(38.2946f32, 51.6963f32), (73.5318, 51.5014), (56.0252, 71.7366), (41.5493, 92.3655), (70.7299, 92.2041)];
    let (src_c, dst_c) = (mean_point(&face.landmarks), mean_point(&target));
    let (mut denom, mut real, mut imag) = (0.0, 0.0, 0.0);
    for (src, dst) in face.landmarks.iter().zip(target) {
        let (sx, sy, dx, dy) = (src.0 - src_c.0, src.1 - src_c.1, dst.0 - dst_c.0, dst.1 - dst_c.1);
        denom += sx * sx + sy * sy;
        real += dx * sx + dy * sy;
        imag += dy * sx - dx * sy;
    }
    ensure!(denom > f32::EPSILON, "YuNet 人脸关键点无法对齐");
    let (a, b) = (real / denom, imag / denom);
    let (tx, ty) = (dst_c.0 - a * src_c.0 + b * src_c.1, dst_c.1 - b * src_c.0 - a * src_c.1);
    let det = a * a + b * b;
    ensure!(det > f32::EPSILON, "SFace 对齐变换无效");

    let mut aligned = RgbImage::new(112, 112);
    for y in 0..112 {
        for x in 0..112 {
            let (dx, dy) = (x as f32 - tx, y as f32 - ty);
            *aligned.get_pixel_mut(x, y) = sample_rgb(image, (a * dx + b * dy) / det, (-b * dx + a * dy) / det);
        }
    }
    Ok(aligned)
}

fn mean_point(points: &[(f32, f32); 5]) -> (f32, f32) {
    let sum = points.iter().fold((0.0, 0.0), |acc, p| (acc.0 + p.0, acc.1 + p.1));
    (sum.0 / 5.0, sum.1 / 5.0)
}

fn sample_rgb(image: &RgbImage, x: f32, y: f32) -> image::Rgb<u8> {
    let (width, height) = image.dimensions();
    if x < 0.0 || y < 0.0 || x >= width.saturating_sub(1) as f32 || y >= height.saturating_sub(1) as f32 {
        return image::Rgb([0, 0, 0]);
    }
    let (x0, y0) = (x.floor() as u32, y.floor() as u32);
    let (x1, y1) = ((x0 + 1).min(width - 1), (y0 + 1).min(height - 1));
    let (wx, wy) = (x - x0 as f32, y - y0 as f32);
    let pts = [image.get_pixel(x0, y0), image.get_pixel(x1, y0), image.get_pixel(x0, y1), image.get_pixel(x1, y1)];
    let mut rgb = [0; 3];
    for c in 0..3 {
        let top = pts[0][c] as f32 * (1.0 - wx) + pts[1][c] as f32 * wx;
        let bottom = pts[2][c] as f32 * (1.0 - wx) + pts[3][c] as f32 * wx;
        rgb[c] = (top * (1.0 - wy) + bottom * wy).round().clamp(0.0, 255.0) as u8;
    }
    image::Rgb(rgb)
}

fn normalize_embedding(embedding: &mut [f32]) -> Result<()> {
    let norm = embedding.iter().map(|v| v * v).sum::<f32>().sqrt();
    ensure!(norm > f32::EPSILON && norm.is_finite(), "人脸 embedding 无效");
    for value in embedding {
        *value /= norm;
    }
    Ok(())
}
