use crate::model_lifecycle::ModelSlot;
use crate::onnx_analysis::model_path;
use anyhow::{anyhow, Context, Result};
use image::{imageops::FilterType, RgbImage};
use ort::{session::Session, value::Tensor};
use rusqlite::{params, Transaction};
use serde_json::json;
use std::{
    collections::VecDeque,
    path::PathBuf,
    sync::{Mutex, OnceLock},
    time::Duration,
};
use tokenizers::{PaddingDirection, PaddingParams, PaddingStrategy, Tokenizer, TruncationParams};

pub use crate::siglip2_vectors::{
    decode_f32_blob, dot_product, dot_product_le_bytes, encode_f32_blob, invalidate_vector_cache,
    search_vectors, search_vectors_with_stats, SIGLIP2_MODEL_NAME,
};
const IMAGE_SIZE: u32 = 224;
const MAX_SEQ_LEN: usize = 64;

struct VisionEngine {
    session: Session,
}

struct TextEngine {
    session: Session,
    tokenizer: Tokenizer,
}

static VISION_SLOT: ModelSlot<VisionEngine> = ModelSlot::new();
static TEXT_SLOT: ModelSlot<TextEngine> = ModelSlot::new();
static TEXT_QUERY_CACHE: OnceLock<Mutex<VecDeque<(String, Vec<f32>)>>> = OnceLock::new();
const TEXT_CACHE_CAP: usize = 256;

fn siglip2_file(filename: &str) -> PathBuf {
    model_path(&format!("siglip2/{filename}"))
}

pub fn vision_installed() -> bool {
    siglip2_file("vision_model_int8.onnx").is_file()
}

pub fn text_installed() -> bool {
    siglip2_file("text_model_int8.onnx").is_file() && siglip2_file("tokenizer.json").is_file()
}

pub fn vision_available() -> bool {
    crate::model_lifecycle::runtime_performance_config().enable_siglip2 && vision_installed()
}

pub fn text_available() -> bool {
    crate::model_lifecycle::runtime_performance_config().enable_siglip2 && text_installed()
}

pub fn is_loaded() -> bool {
    VISION_SLOT.is_loaded() || TEXT_SLOT.is_loaded()
}

pub fn unload_if_idle(ttl: Duration) -> usize {
    usize::from(VISION_SLOT.unload_if_idle(ttl)) + usize::from(TEXT_SLOT.unload_if_idle(ttl))
}

pub fn force_unload() -> usize {
    usize::from(VISION_SLOT.force_unload()) + usize::from(TEXT_SLOT.force_unload())
}

pub fn embed_image(preview: &RgbImage) -> Result<Vec<f32>> {
    VISION_SLOT.with_model(load_vision, |engine| {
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
        let outputs = engine.session.run(ort::inputs!["pixel_values" => tensor])?;
        let pooler = outputs
            .get("pooler_output")
            .unwrap_or(&outputs[outputs.len() - 1]);
        let (_, raw) = pooler.try_extract_tensor::<f32>()?;
        normalize_l2(raw.to_vec())
    })
}

pub fn format_siglip2_text_prompt(cleaned: &str) -> String {
    // 实测英文短词在 SigLIP2 预训练模板 "a photo of {query}" 下区分度显著更高，中文与长句保持原样
    let is_short_ascii = cleaned.is_ascii()
        && !cleaned.contains(['.', ',', ':', ';', '?', '!', '"', '\'', '/'])
        && !cleaned.starts_with("a photo of ")
        && !cleaned.starts_with("this is ")
        && !cleaned.starts_with("photo of ")
        && (1..=4).contains(&cleaned.split_whitespace().count());
    if is_short_ascii {
        format!("a photo of {cleaned}")
    } else {
        cleaned.to_string()
    }
}

pub fn embed_text(query: &str) -> Result<Vec<f32>> {
    let cleaned = query.trim().to_lowercase();
    if cleaned.is_empty() {
        return Err(anyhow!("语义查询文本不能为空"));
    }
    let cache = TEXT_QUERY_CACHE.get_or_init(|| Mutex::new(VecDeque::with_capacity(TEXT_CACHE_CAP)));
    if let Some(hit) = cache
        .lock()
        .unwrap_or_else(|e| e.into_inner())
        .iter()
        .find(|(k, _)| k == &cleaned)
        .map(|(_, v)| v.clone())
    {
        return Ok(hit);
    }
    let prompt = format_siglip2_text_prompt(&cleaned);
    let vec = TEXT_SLOT.with_model(load_text, |engine| {
        let encoding = engine
            .tokenizer
            .encode(prompt.as_str(), true)
            .map_err(|e| anyhow!("SigLIP2 分词失败: {e}"))?;
        let mut ids: Vec<i64> = encoding.get_ids().iter().map(|&id| id as i64).collect();
        ids.resize(MAX_SEQ_LEN, 0);
        let tensor = Tensor::from_array(([1usize, MAX_SEQ_LEN], ids))?;
        let outputs = engine.session.run(ort::inputs!["input_ids" => tensor])?;
        let pooler = outputs
            .get("pooler_output")
            .unwrap_or(&outputs[outputs.len() - 1]);
        let (_, raw) = pooler.try_extract_tensor::<f32>()?;
        normalize_l2(raw.to_vec())
    })?;
    let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
    if guard.len() >= TEXT_CACHE_CAP {
        guard.pop_front();
    }
    guard.push_back((cleaned, vec.clone()));
    Ok(vec)
}

fn load_cpu_int8_session(path: &std::path::Path, model_name: &str) -> Result<Session> {
    let mut builder = Session::builder(crate::onnx_analysis::runtime()?)
        .map_err(|e| anyhow!(e.to_string()))?;
    builder = builder
        .with_intra_threads(4)
        .map_err(|e| anyhow!(e.to_string()))?
        .with_inter_threads(1)
        .map_err(|e| anyhow!(e.to_string()))?
        .with_memory_pattern(true)
        .map_err(|e| anyhow!(e.to_string()))?;
    builder
        .commit_from_file(path)
        .with_context(|| format!("载入 {model_name} INT8 CPU 会话失败: {}", path.display()))
}

fn load_vision() -> Result<VisionEngine> {
    let path = siglip2_file("vision_model_int8.onnx");
    let session = load_cpu_int8_session(&path, "SigLIP2 Vision")?;
    Ok(VisionEngine { session })
}

fn load_text() -> Result<TextEngine> {
    let model = siglip2_file("text_model_int8.onnx");
    let tok_path = siglip2_file("tokenizer.json");
    let mut tokenizer = Tokenizer::from_file(&tok_path)
        .map_err(|e| anyhow!("加载 SigLIP2 tokenizer 失败 ({}): {e}", tok_path.display()))?;
    tokenizer.with_padding(Some(PaddingParams {
        strategy: PaddingStrategy::Fixed(MAX_SEQ_LEN),
        direction: PaddingDirection::Right,
        pad_id: 0,
        pad_type_id: 0,
        pad_token: "<pad>".to_string(),
        ..Default::default()
    }));
    tokenizer
        .with_truncation(Some(TruncationParams {
            max_length: MAX_SEQ_LEN,
            ..Default::default()
        }))
        .map_err(|e| anyhow!("配置 SigLIP2 truncation 失败: {e}"))?;
    let session = load_cpu_int8_session(&model, "SigLIP2 Text")?;
    Ok(TextEngine { session, tokenizer })
}

pub fn persist_semantic_vector(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    embedding: &[f32],
    now: &str,
) -> Result<()> {
    let blob = encode_f32_blob(embedding);
    tx.execute(
        "INSERT OR REPLACE INTO analysis_semantic_vectors(
            asset_id, library_id, model_name, dim, vector_blob, updated_at
         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
        params![
            asset_id,
            library_id,
            SIGLIP2_MODEL_NAME,
            embedding.len() as i64,
            blob,
            now
        ],
    )?;
    let payload = json!({
        "model": SIGLIP2_MODEL_NAME,
        "dim": embedding.len(),
        "storage": "analysis_semantic_vectors.vector_blob"
    });
    tx.execute(
        "INSERT OR REPLACE INTO asset_signals(
            signal_id, asset_id, signal_type, extractor_name, extractor_version,
            confidence, text_summary, payload_json, created_at, updated_at
         ) VALUES(?1, ?2, 'semantic_embedding', ?3, '1', 1.0, ?4, ?5, ?6, ?6)",
        params![
            format!("signal-{asset_id}-siglip2"),
            asset_id,
            SIGLIP2_MODEL_NAME,
            format!("SigLIP2 {} 维语义向量", embedding.len()),
            payload.to_string(),
            now,
        ],
    )?;
    Ok(())
}

fn normalize_l2(mut values: Vec<f32>) -> Result<Vec<f32>> {
    let norm = values.iter().map(|v| v * v).sum::<f32>().sqrt();
    if !norm.is_finite() || norm <= f32::EPSILON {
        return Err(anyhow!("SigLIP2 输出向量无效"));
    }
    for v in &mut values {
        *v /= norm;
    }
    Ok(values)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn f32_blob_roundtrip_and_cosine_work() {
        let a = normalize_l2(vec![1.0, 2.0, 3.0, 4.0]).unwrap();
        let blob = encode_f32_blob(&a);
        assert_eq!(blob.len(), 16);
        let decoded = decode_f32_blob(&blob);
        assert!((dot_product(&a, &decoded) - 1.0).abs() < 1e-5);
    }
}
