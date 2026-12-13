use crate::model_lifecycle::ModelSlot;
use crate::onnx_analysis::{load_coreml_session, model_path, planar_tensor};
use anyhow::{anyhow, Result};
use image::RgbImage;
use ort::{session::Session, value::Tensor};
use std::time::Duration;

const YOLOX_SIZE: u32 = 640;
const YOLOX_COLUMNS: usize = 85;
const COCO_LABELS: [&str; 80] = [
    "person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck", "boat", "traffic light",
    "fire hydrant", "stop sign", "parking meter", "bench", "bird", "cat", "dog", "horse", "sheep", "cow",
    "elephant", "bear", "zebra", "giraffe", "backpack", "umbrella", "handbag", "tie", "suitcase", "frisbee",
    "skis", "snowboard", "sports ball", "kite", "baseball bat", "baseball glove", "skateboard", "surfboard", "tennis racket", "bottle",
    "wine glass", "cup", "fork", "knife", "spoon", "bowl", "banana", "apple", "sandwich", "orange",
    "broccoli", "carrot", "hot dog", "pizza", "donut", "cake", "chair", "couch", "potted plant", "bed",
    "dining table", "toilet", "tv", "laptop", "mouse", "remote", "keyboard", "cell phone", "microwave", "oven",
    "toaster", "sink", "refrigerator", "book", "clock", "vase", "scissors", "teddy bear", "hair drier", "toothbrush",
];

#[derive(Debug, Clone)]
pub struct ObjectDetection {
    pub label: String,
    pub confidence: f32,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

struct YoloXModel {
    session: Session,
    input_name: String,
}

static YOLOX: ModelSlot<YoloXModel> = ModelSlot::new();

pub fn yolo_installed() -> bool {
    model_path("object_detection_yolox_2022nov.onnx").is_file()
}

pub fn yolo_available() -> bool {
    crate::model_lifecycle::runtime_performance_config().enable_yolox && yolo_installed()
}

pub fn is_loaded() -> bool {
    YOLOX.is_loaded()
}

pub fn unload_if_idle(ttl: Duration) -> bool {
    YOLOX.unload_if_idle(ttl)
}

pub fn force_unload() -> bool {
    YOLOX.force_unload()
}

pub fn detect_objects(preview: &RgbImage) -> Result<Vec<ObjectDetection>> {
    let (source_width, source_height) = preview.dimensions();
    if source_width > YOLOX_SIZE || source_height > YOLOX_SIZE {
        return Err(anyhow!("YOLOX 预览图超过 640px 边界"));
    }
    // 在 ModelSlot 锁外完成 BGR 平面张量转换，OpenCV Zoo YOLOX 权重训练输入为 BGR [0..255]
    let input = planar_tensor(preview, YOLOX_SIZE, YOLOX_SIZE, 114.0, true);
    YOLOX.with_model(load_yolox, |model| {
        run_yolox(model, input, source_width, source_height, 0.25)
    })
}

fn load_yolox() -> Result<YoloXModel> {
    let path = model_path("object_detection_yolox_2022nov.onnx");
    let (session, input_name) = load_coreml_session(&path, "YOLOX")?;
    Ok(YoloXModel { session, input_name })
}

fn run_yolox(
    model: &mut YoloXModel,
    input: Vec<f32>,
    source_width: u32,
    source_height: u32,
    minimum_confidence: f32,
) -> Result<Vec<ObjectDetection>> {
    let ratio = 1.0;
    let tensor = Tensor::from_array(([1usize, 3, 640, 640], input))?;
    let outputs = model
        .session
        .run(ort::inputs![model.input_name.as_str() => tensor])?;
    let (shape, values) = outputs[0].try_extract_tensor::<f32>()?;
    if values.len() != 8400 * YOLOX_COLUMNS {
        return Err(anyhow!("YOLOX 输出形状不符合 YOLOX-S COCO 模型预期: {shape:?}"));
    }

    let mut detections = Vec::new();
    let mut offset = 0usize;
    for stride in [8usize, 16, 32] {
        let grid = 640 / stride;
        for index in 0..grid * grid {
            let base = (offset + index) * YOLOX_COLUMNS;
            let objectness = values[base + 4];
            if objectness < minimum_confidence {
                continue;
            }
            let (class_index, class_score) = values[base + 5..base + YOLOX_COLUMNS]
                .iter()
                .enumerate()
                .max_by(|left, right| left.1.total_cmp(right.1))
                .ok_or_else(|| anyhow!("YOLOX 类别输出为空"))?;
            let confidence = objectness * *class_score;
            if !confidence.is_finite() || confidence < minimum_confidence {
                continue;
            }

            let column = index % grid;
            let row = index / grid;
            let center_x = (values[base] + column as f32) * stride as f32;
            let center_y = (values[base + 1] + row as f32) * stride as f32;
            let box_width = values[base + 2].exp() * stride as f32;
            let box_height = values[base + 3].exp() * stride as f32;
            if ![center_x, center_y, box_width, box_height]
                .iter()
                .all(|value| value.is_finite())
            {
                continue;
            }

            let left = ((center_x - box_width / 2.0) / ratio).clamp(0.0, source_width as f32);
            let top = ((center_y - box_height / 2.0) / ratio).clamp(0.0, source_height as f32);
            let right = ((center_x + box_width / 2.0) / ratio).clamp(0.0, source_width as f32);
            let bottom = ((center_y + box_height / 2.0) / ratio).clamp(0.0, source_height as f32);
            if right - left < 12.0 || bottom - top < 12.0 {
                continue;
            }
            detections.push(ObjectDetection {
                label: COCO_LABELS[class_index].to_string(),
                confidence,
                x: left / source_width as f32,
                y: top / source_height as f32,
                width: (right - left) / source_width as f32,
                height: (bottom - top) / source_height as f32,
            });
        }
        offset += grid * grid;
    }
    Ok(suppress_objects(detections))
}

fn suppress_objects(mut detections: Vec<ObjectDetection>) -> Vec<ObjectDetection> {
    detections.sort_by(|left, right| right.confidence.total_cmp(&left.confidence));
    let mut kept: Vec<ObjectDetection> = Vec::new();
    'candidate: for detection in detections {
        for existing in &kept {
            if detection.label == existing.label && box_iou(&detection, existing) > 0.45 {
                continue 'candidate;
            }
        }
        kept.push(detection);
    }
    kept
}

fn box_iou(left: &ObjectDetection, right: &ObjectDetection) -> f32 {
    let x0 = left.x.max(right.x);
    let y0 = left.y.max(right.y);
    let x1 = (left.x + left.width).min(right.x + right.width);
    let y1 = (left.y + left.height).min(right.y + right.height);
    let intersection = (x1 - x0).max(0.0) * (y1 - y0).max(0.0);
    let union = left.width * left.height + right.width * right.height - intersection;
    if union <= 0.0 {
        0.0
    } else {
        intersection / union
    }
}
