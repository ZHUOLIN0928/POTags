use crate::model_lifecycle::ModelSlot;
use crate::onnx_analysis::model_path;
use anyhow::{anyhow, Context, Result};
use image::{imageops::FilterType, RgbImage};
use ort::{session::Session, value::Tensor};
use std::{path::PathBuf, time::Duration};

const IMAGE_SIZE: u32 = 224;
pub const NSFW_MODEL_FILE: &str = "nsfw/nsfw_vit_int8.onnx";

struct NsfwEngine {
    session: Session,
    input_name: String,
}

static NSFW_SLOT: ModelSlot<NsfwEngine> = ModelSlot::new();

pub fn nsfw_model_path() -> PathBuf {
    model_path(NSFW_MODEL_FILE)
}

pub fn nsfw_installed() -> bool {
    nsfw_model_path().is_file()
}

pub fn nsfw_available() -> bool {
    crate::model_lifecycle::runtime_performance_config().enable_nsfw && nsfw_installed()
}

pub fn is_loaded() -> bool {
    NSFW_SLOT.is_loaded()
}

pub fn unload_if_idle(ttl: Duration) -> bool {
    NSFW_SLOT.unload_if_idle(ttl)
}

pub fn force_unload() -> bool {
    NSFW_SLOT.force_unload()
}

fn load_nsfw() -> Result<NsfwEngine> {
    let path = nsfw_model_path();
    let mut builder = Session::builder(crate::onnx_analysis::runtime()?)
        .map_err(|e| anyhow!(e.to_string()))?;
    builder = builder
        .with_intra_threads(2)
        .map_err(|e| anyhow!(e.to_string()))?
        .with_inter_threads(1)
        .map_err(|e| anyhow!(e.to_string()))?
        .with_memory_pattern(true)
        .map_err(|e| anyhow!(e.to_string()))?;
    let session = builder
        .commit_from_file(&path)
        .with_context(|| format!("载入 Falconsai NSFW INT8 模型失败: {}", path.display()))?;
    let input_name = session
        .inputs()
        .first()
        .map(|i| i.name().to_string())
        .unwrap_or_else(|| "pixel_values".to_string());
    Ok(NsfwEngine { session, input_name })
}

/// 使用专用本地 `Falconsai/nsfw_image_detection` (ViT-base INT8 ONNX) 输出 `[0, 1]` 敏感概率。
/// 模型未安装时返回 `Ok(None)`，绝不回退到通用图文模型瞎猜。
pub fn classify_nsfw_probability(preview: &RgbImage) -> Result<Option<f32>> {
    if !nsfw_available() {
        return Ok(None);
    }
    let prob = NSFW_SLOT.with_model(load_nsfw, |engine| {
        let resized = image::imageops::resize(preview, IMAGE_SIZE, IMAGE_SIZE, FilterType::Triangle);
        let plane = (IMAGE_SIZE * IMAGE_SIZE) as usize;
        let mut input = vec![0.0f32; plane * 3];
        for (x, y, pixel) in resized.enumerate_pixels() {
            let idx = y as usize * IMAGE_SIZE as usize + x as usize;
            input[idx] = pixel[0] as f32 / 127.5 - 1.0;
            input[plane + idx] = pixel[1] as f32 / 127.5 - 1.0;
            input[2 * plane + idx] = pixel[2] as f32 / 127.5 - 1.0;
        }
        let tensor = Tensor::from_array(([1usize, 3, IMAGE_SIZE as usize, IMAGE_SIZE as usize], input))?;
        let outputs = engine
            .session
            .run(ort::inputs![engine.input_name.as_str() => tensor])?;
        let (_, logits) = outputs[0].try_extract_tensor::<f32>()?;
        if logits.len() < 2 {
            return Err(anyhow!("NSFW 模型输出维度异常: {}", logits.len()));
        }
        // id2label: 0 = normal, 1 = nsfw
        let m = logits[0].max(logits[1]);
        let e0 = (logits[0] - m).exp();
        let e1 = (logits[1] - m).exp();
        let p_nsfw = e1 / (e0 + e1);
        Ok(if p_nsfw.is_finite() { p_nsfw.clamp(0.0, 1.0) } else { 0.0 })
    })?;
    Ok(Some(prob))
}
