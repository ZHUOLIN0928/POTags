use anyhow::Result;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};

/// 归一化检测框。检测模型在降采样图上输出坐标，后端把它映射回原图。
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
pub struct NormalizedBox {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
    pub confidence: f32,
}

impl NormalizedBox {
    pub fn clamp(self) -> Self {
        let x = self.x.clamp(0.0, 1.0);
        let y = self.y.clamp(0.0, 1.0);
        let right = (self.x + self.width).clamp(x, 1.0);
        let bottom = (self.y + self.height).clamp(y, 1.0);
        Self { x, y, width: right - x, height: bottom - y, confidence: self.confidence.clamp(0.0, 1.0) }
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
pub struct PixelRect { pub x: u32, pub y: u32, pub width: u32, pub height: u32 }

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CropRequest {
    pub source_path: PathBuf,
    pub rect: PixelRect,
    pub label: String,
    pub confidence: f32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct RegionSignal {
    pub label: String,
    pub confidence: f32,
    pub rect: PixelRect,
    pub signal_type: String,
    pub text_summary: Option<String>,
    pub payload: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PipelineResult {
    pub source_path: PathBuf,
    pub original_width: u32,
    pub original_height: u32,
    pub detector_width: u32,
    pub detector_height: u32,
    pub regions: Vec<RegionSignal>,
    pub combined_payload: Value,
}

pub trait RegionDetector: Send + Sync {
    fn detect(&self, source_path: &Path, detector_width: u32, detector_height: u32) -> Result<Vec<(String, NormalizedBox)>>;
}

pub trait RegionRecognizer: Send + Sync {
    fn recognize(&self, crop: &CropRequest) -> Result<Vec<RegionSignal>>;
}

/// 默认 detector 保留整图区域，保证没有检测模型时仍然可以执行 EXIF/来源管线。
pub struct FullFrameDetector;
impl RegionDetector for FullFrameDetector {
    fn detect(&self, _source_path: &Path, _detector_width: u32, _detector_height: u32) -> Result<Vec<(String, NormalizedBox)>> {
        Ok(vec![("full_frame".into(), NormalizedBox { x: 0.0, y: 0.0, width: 1.0, height: 1.0, confidence: 1.0 })])
    }
}

pub struct MetadataRecognizer;
impl RegionRecognizer for MetadataRecognizer {
    fn recognize(&self, crop: &CropRequest) -> Result<Vec<RegionSignal>> {
        Ok(vec![RegionSignal {
            label: crop.label.clone(), confidence: crop.confidence, rect: crop.rect,
            signal_type: "exif_extended".into(), text_summary: None,
            payload: json!({"source":"metadata_pipeline","crop":crop.rect}),
        }])
    }
}

pub struct AnalysisPipeline<D, R> { detector: D, recognizer: R, max_detector_edge: u32, padding: f32 }

impl<D: RegionDetector, R: RegionRecognizer> AnalysisPipeline<D, R> {
    pub fn new(detector: D, recognizer: R) -> Self { Self { detector, recognizer, max_detector_edge: 1280, padding: 0.04 } }
    pub fn with_detector_edge(mut self, edge: u32) -> Self { self.max_detector_edge = edge.max(256); self }
    pub fn analyze(&self, source_path: impl AsRef<Path>) -> Result<PipelineResult> {
        let source_path = source_path.as_ref().to_path_buf();
        let (width, height) = image::image_dimensions(&source_path)?;
        let scale = (self.max_detector_edge as f32 / width.max(height) as f32).min(1.0);
        let detector_width = ((width as f32 * scale).round() as u32).max(1);
        let detector_height = ((height as f32 * scale).round() as u32).max(1);
        let detections = self.detector.detect(&source_path, detector_width, detector_height)?;
        let mut regions = Vec::new();
        for (label, normalized) in detections {
            let rect = self.to_original_rect(normalized.clamp(), width, height);
            let request = CropRequest { source_path: source_path.clone(), rect, label, confidence: normalized.confidence };
            regions.extend(self.recognizer.recognize(&request)?);
        }
        let combined_payload = json!({
            "pipeline_version": "0.1",
            "detector_size": {"width": detector_width, "height": detector_height},
            "original_size": {"width": width, "height": height},
            "regions": regions.iter().map(|r| json!({"label":r.label,"confidence":r.confidence,"rect":r.rect,"signal_type":r.signal_type})).collect::<Vec<_>>()
        });
        Ok(PipelineResult { source_path, original_width: width, original_height: height, detector_width, detector_height, regions, combined_payload })
    }

    fn to_original_rect(&self, b: NormalizedBox, width: u32, height: u32) -> PixelRect {
        let pad_x = b.width * self.padding; let pad_y = b.height * self.padding;
        let x0 = ((b.x - pad_x).clamp(0.0, 1.0) * width as f32).floor() as u32;
        let y0 = ((b.y - pad_y).clamp(0.0, 1.0) * height as f32).floor() as u32;
        let x1 = (((b.x + b.width + pad_x).clamp(0.0, 1.0)) * width as f32).ceil() as u32;
        let y1 = (((b.y + b.height + pad_y).clamp(0.0, 1.0)) * height as f32).ceil() as u32;
        PixelRect { x: x0, y: y0, width: x1.saturating_sub(x0).max(1), height: y1.saturating_sub(y0).max(1) }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use image::{ImageBuffer, Rgb};
    use tempfile::tempdir;

    #[test]
    fn maps_low_resolution_detection_back_to_original() {
        let dir = tempdir().unwrap(); let path = dir.path().join("photo.jpg");
        ImageBuffer::<Rgb<u8>, _>::new(4000, 3000).save(&path).unwrap();
        struct Detector;
        impl RegionDetector for Detector { fn detect(&self, _: &Path, _: u32, _: u32) -> Result<Vec<(String, NormalizedBox)>> { Ok(vec![("face".into(), NormalizedBox{x:0.25,y:0.25,width:0.25,height:0.25,confidence:0.9})]) } }
        let result = AnalysisPipeline::new(Detector, MetadataRecognizer).analyze(&path).unwrap();
        assert_eq!(result.original_width, 4000); assert_eq!(result.regions[0].rect.x, 960); assert_eq!(result.regions[0].rect.y, 720); assert!(result.regions[0].rect.width > 1000);
    }
}
