use crate::model_lifecycle::ModelSlot;
use crate::onnx_analysis::{model_path, preprocess_vit_224};
use anyhow::{anyhow, Context, Result};
use image::RgbImage;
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
    let force_cpu = std::env::var("POTAGS_VIT_EP")
        .map(|v| v.eq_ignore_ascii_case("cpu"))
        .unwrap_or(false);
    if !force_cpu {
        if let Ok((session, input_name)) =
            crate::onnx_analysis::load_coreml_session(&path, "Falconsai NSFW")
        {
            return Ok(NsfwEngine { session, input_name });
        }
    }
    let mut builder = Session::builder(crate::onnx_analysis::runtime()?)
        .map_err(|e| anyhow!(e.to_string()))?;
    builder = builder
        .with_execution_providers([ort::ep::CPU::default().build()])
        .map_err(|e| anyhow!(e.to_string()))?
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
    let input = preprocess_vit_224(preview);
    let prob = NSFW_SLOT.with_model(load_nsfw, |engine| run_nsfw_single(engine, input))?;
    Ok(Some(prob))
}

/// 批量 NSFW ViT 推理（直接复用 SigLIP2 已计算的 224x224 CatmullRom 张量，单锁连跑 batch=1 守住 16GB 内存红线）。
pub fn classify_nsfw_batch(tensors: &[&[f32]]) -> Result<Vec<Option<f32>>> {
    if tensors.is_empty() || !nsfw_available() {
        return Ok(vec![None; tensors.len()]);
    }
    NSFW_SLOT.with_model(load_nsfw, |engine| {
        let mut results = Vec::with_capacity(tensors.len());
        let mut logged_err = false;
        for t in tensors {
            match run_nsfw_single(engine, t.to_vec()) {
                Ok(prob) => results.push(Some(prob)),
                Err(err) => {
                    if !logged_err {
                        eprintln!("[onnx_nsfw] 批量推理单张失败: {err:#}");
                        logged_err = true;
                    }
                    results.push(None);
                }
            }
        }
        Ok(results)
    })
}

fn run_nsfw_single(engine: &mut NsfwEngine, input: Vec<f32>) -> Result<f32> {
    let tensor = Tensor::from_array(([1usize, 3, IMAGE_SIZE as usize, IMAGE_SIZE as usize], input))?;
    let outputs = engine
        .session
        .run(ort::inputs![engine.input_name.as_str() => tensor])?;
    let (_, logits) = outputs[0].try_extract_tensor::<f32>()?;
    if logits.len() < 2 {
        return Err(anyhow!("NSFW 模型输出维度异常: {}", logits.len()));
    }
    Ok(softmax_nsfw(logits[0], logits[1]))
}

#[inline]
fn softmax_nsfw(l0: f32, l1: f32) -> f32 {
    let m = l0.max(l1);
    let e0 = (l0 - m).exp();
    let e1 = (l1 - m).exp();
    let p = e1 / (e0 + e1);
    if p.is_finite() { p.clamp(0.0, 1.0) } else { 0.0 }
}
