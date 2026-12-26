use crate::model_lifecycle::ModelSlot;
use crate::onnx_analysis::{model_path, preprocess_vit_224};
use anyhow::{anyhow, Context, Result};
use image::RgbImage;
use ort::{session::Session, value::Tensor};
use rusqlite::{params, Transaction};
use serde_json::json;
use std::{
    collections::VecDeque,
    path::PathBuf,
    sync::{
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
        Mutex, OnceLock,
    },
    time::{Duration, Instant},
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
    is_cpu_only: bool,
}

struct TextEngine {
    session: Session,
    tokenizer: Tokenizer,
}

static VISION_SLOT: ModelSlot<VisionEngine> = ModelSlot::new();
static VISION_CPU_SLOT: ModelSlot<VisionEngine> = ModelSlot::new();
static TEXT_SLOT: ModelSlot<TextEngine> = ModelSlot::new();
static TEXT_QUERY_CACHE: OnceLock<Mutex<VecDeque<(String, Vec<f32>)>>> = OnceLock::new();
static COREML_CONSECUTIVE_FULL_FAILS: AtomicUsize = AtomicUsize::new(0);
static COREML_CIRCUIT_OPEN: AtomicBool = AtomicBool::new(false);
static COREML_CIRCUIT_OPENED_AT: OnceLock<Mutex<Option<Instant>>> = OnceLock::new();
static COREML_CIRCUIT_TRIPS: AtomicU64 = AtomicU64::new(0);
const COREML_CIRCUIT_THRESHOLD: usize = 3;
const COREML_CIRCUIT_COOLDOWN: Duration = Duration::from_secs(900);
const TEXT_CACHE_CAP: usize = 256;

pub fn coreml_circuit_trips() -> u64 {
    COREML_CIRCUIT_TRIPS.load(Ordering::Relaxed)
}

fn coreml_circuit_is_open() -> bool {
    if !COREML_CIRCUIT_OPEN.load(Ordering::Relaxed) {
        return false;
    }
    let lock = COREML_CIRCUIT_OPENED_AT.get_or_init(|| Mutex::new(None));
    let mut guard = lock.lock().unwrap_or_else(|e| e.into_inner());
    if guard.is_some_and(|at| at.elapsed() >= COREML_CIRCUIT_COOLDOWN) {
        *guard = None;
        COREML_CONSECUTIVE_FULL_FAILS.store(0, Ordering::Relaxed);
        COREML_CIRCUIT_OPEN.store(false, Ordering::Relaxed);
        eprintln!("[siglip2] CoreML 熔断冷却已满 15 分钟，重置熔断并恢复尝试 CoreML");
        return false;
    }
    true
}

fn trip_coreml_circuit() {
    if !COREML_CIRCUIT_OPEN.swap(true, Ordering::Relaxed) {
        let lock = COREML_CIRCUIT_OPENED_AT.get_or_init(|| Mutex::new(None));
        *lock.lock().unwrap_or_else(|e| e.into_inner()) = Some(Instant::now());
        COREML_CIRCUIT_TRIPS.fetch_add(1, Ordering::Relaxed);
        let _ = VISION_SLOT.force_unload();
        eprintln!("[siglip2] CoreML 连续 3 批全败，已自动熔断直切 CPU INT8（15 分钟后自动重试）");
    }
}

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
    VISION_SLOT.is_loaded() || VISION_CPU_SLOT.is_loaded() || TEXT_SLOT.is_loaded()
}

pub fn unload_if_idle(ttl: Duration) -> usize {
    let cpu_ttl = ttl.min(Duration::from_secs(15));
    usize::from(VISION_SLOT.unload_if_idle(ttl))
        + usize::from(VISION_CPU_SLOT.unload_if_idle(cpu_ttl))
        + usize::from(TEXT_SLOT.unload_if_idle(ttl))
}

pub fn force_unload() -> usize {
    if let Some(cache) = TEXT_QUERY_CACHE.get() {
        cache.lock().unwrap_or_else(|e| e.into_inner()).clear();
    }
    crate::semantic_tags::clear_lexicon_cache();
    usize::from(VISION_SLOT.force_unload())
        + usize::from(VISION_CPU_SLOT.force_unload())
        + usize::from(TEXT_SLOT.force_unload())
}

pub fn embed_image(preview: &RgbImage) -> Result<Vec<f32>> {
    let input = preprocess_vit_224(preview);
    if coreml_circuit_is_open() {
        return VISION_CPU_SLOT.with_model(load_vision_cpu, |cpu| run_vision_single(cpu, input));
    }
    let mut already_cpu = false;
    let primary = VISION_SLOT.with_model(load_vision, |engine| {
        already_cpu = engine.is_cpu_only;
        run_vision_single(engine, input.clone())
    });
    match primary {
        Ok(vec) => {
            if !already_cpu {
                COREML_CONSECUTIVE_FULL_FAILS.store(0, Ordering::Relaxed);
            }
            Ok(vec)
        }
        Err(err) if already_cpu => Err(err),
        Err(err) => {
            eprintln!("[siglip2] 视觉主会话推理失败，回退 CPU INT8 重试: {err:#}");
            VISION_CPU_SLOT.with_model(load_vision_cpu, |cpu| run_vision_single(cpu, input))
        }
    }
}

/// 批量 SigLIP2 图像向量推理（复用外部并行预处理好的 224x224 CatmullRom 张量，单锁连跑 batch=1 防止 ORT CPU ViT 内存池因 N>1 暴涨至 4GB+）。
/// 若 CoreML EP 发生 FP16 溢出（NaN/Inf）或运行时错误，自动对失败项回退 CPU INT8 重试。
pub fn embed_images_batch(tensors: &[&[f32]]) -> Result<Vec<Option<Vec<f32>>>> {
    if tensors.is_empty() {
        return Ok(Vec::new());
    }
    let mut results: Vec<Option<Vec<f32>>> = vec![None; tensors.len()];
    let mut failed: Vec<(usize, String)> = Vec::new();
    let mut already_cpu = false;
    let primary_err = if coreml_circuit_is_open() {
        let mut first_cpu_err: Option<String> = None;
        VISION_CPU_SLOT.with_model(load_vision_cpu, |cpu| {
            for (idx, t) in tensors.iter().enumerate() {
                match run_vision_single(cpu, t.to_vec()) {
                    Ok(vec) => results[idx] = Some(vec),
                    Err(err) if first_cpu_err.is_none() => first_cpu_err = Some(err.to_string()),
                    Err(_) => {}
                }
            }
            Ok(())
        })?;
        if let Some(err) = first_cpu_err {
            eprintln!("[siglip2] CPU 视觉推理存在失败项，示例: {err}");
        }
        return Ok(results);
    } else {
        VISION_SLOT
            .with_model(load_vision, |engine| {
                already_cpu = engine.is_cpu_only;
                for (idx, t) in tensors.iter().enumerate() {
                    match run_vision_single(engine, t.to_vec()) {
                        Ok(vec) => results[idx] = Some(vec),
                        Err(err) => failed.push((idx, err.to_string())),
                    }
                }
                Ok(())
            })
            .err()
    };

    let coreml_all_failed = !already_cpu && failed.len() == tensors.len();
    if !already_cpu && primary_err.is_none() && results.iter().any(Option::is_some) {
        COREML_CONSECUTIVE_FULL_FAILS.store(0, Ordering::Relaxed);
    }

    let retry_indices: Vec<usize> = if let Some(err) = primary_err {
        eprintln!(
            "[siglip2] 视觉主会话不可用，回退 CPU INT8 整批重试 ({} 张): {err:#}",
            tensors.len()
        );
        (0..tensors.len()).collect()
    } else if !already_cpu && !failed.is_empty() {
        failed.iter().map(|(idx, _)| *idx).collect()
    } else {
        if !failed.is_empty() {
            eprintln!("[siglip2] CPU 视觉推理失败 {} 张，示例: {}", failed.len(), failed[0].1);
        }
        return Ok(results);
    };

    let mut recovered = 0usize;
    let mut first_cpu_err: Option<String> = None;
    let cpu_res = VISION_CPU_SLOT.with_model(load_vision_cpu, |cpu| {
        for &idx in &retry_indices {
            match run_vision_single(cpu, tensors[idx].to_vec()) {
                Ok(vec) => { results[idx] = Some(vec); recovered += 1; }
                Err(err) if first_cpu_err.is_none() => first_cpu_err = Some(err.to_string()),
                Err(_) => {}
            }
        }
        Ok(())
    });
    match cpu_res {
        Ok(()) => {
            if coreml_all_failed && recovered > 0 {
                let fails = COREML_CONSECUTIVE_FULL_FAILS.fetch_add(1, Ordering::Relaxed) + 1;
                if fails >= COREML_CIRCUIT_THRESHOLD {
                    trip_coreml_circuit();
                }
            }
            let tail = first_cpu_err.map(|e| format!("，剩余失败示例: {e}")).unwrap_or_default();
            eprintln!("[siglip2] CPU INT8 回退完成: 恢复 {}/{} 张{tail}", recovered, retry_indices.len());
            Ok(results)
        }
        Err(cpu_err) if results.iter().any(Option::is_some) => {
            eprintln!("[siglip2] CPU INT8 回退会话加载失败（保留已成功结果）: {cpu_err:#}");
            Ok(results)
        }
        Err(cpu_err) => Err(cpu_err),
    }
}

fn run_vision_single(engine: &mut VisionEngine, input: Vec<f32>) -> Result<Vec<f32>> {
    let tensor = Tensor::from_array(([1usize, 3, IMAGE_SIZE as usize, IMAGE_SIZE as usize], input))?;
    let outputs = engine.session.run(ort::inputs!["pixel_values" => tensor])?;
    let pooler = outputs
        .get("pooler_output")
        .unwrap_or(&outputs[outputs.len() - 1]);
    let (_, raw) = pooler.try_extract_tensor::<f32>()?;
    normalize_l2(raw.to_vec())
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
        .with_execution_providers([ort::ep::CPU::default().build()])
        .map_err(|e| anyhow!(e.to_string()))?
        .with_intra_threads(2)
        .map_err(|e| anyhow!(e.to_string()))?
        .with_inter_threads(1)
        .map_err(|e| anyhow!(e.to_string()))?
        .with_memory_pattern(true)
        .map_err(|e| anyhow!(e.to_string()))?;
    builder
        .commit_from_file(path)
        .with_context(|| format!("载入 {model_name} INT8 CPU 会话失败: {}", path.display()))
}

fn load_vision_cpu() -> Result<VisionEngine> {
    let path = siglip2_file("vision_model_int8.onnx");
    let session = load_cpu_int8_session(&path, "SigLIP2 Vision CPU Fallback")?;
    Ok(VisionEngine { session, is_cpu_only: true })
}

fn load_vision() -> Result<VisionEngine> {
    let path = siglip2_file("vision_model_int8.onnx");
    let force_cpu = std::env::var("POTAGS_VIT_EP").map(|v| v.eq_ignore_ascii_case("cpu")).unwrap_or(false);
    // Apple Silicon 实测 CoreML EP（带外置盘 ort-cache）使 20 图全管线提速 3.12x（44.45s -> 14.27s），
    // 且语义检索结果与 CPU 100% 一致；若环境不支持 CoreML 则自动无缝回退 CPU INT8。
    if !force_cpu {
        if let Ok((session, _)) = crate::onnx_analysis::load_coreml_session(&path, "SigLIP2 Vision") {
            return Ok(VisionEngine { session, is_cpu_only: false });
        }
    }
    let session = load_cpu_int8_session(&path, "SigLIP2 Vision")?;
    Ok(VisionEngine { session, is_cpu_only: true })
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

    #[test]
    fn normalize_l2_rejects_nan_inf_and_zero() {
        assert!(normalize_l2(vec![f32::NAN, 1.0]).is_err());
        assert!(normalize_l2(vec![f32::INFINITY, 1.0]).is_err());
        assert!(normalize_l2(vec![f32::NEG_INFINITY, 1.0]).is_err());
        assert!(normalize_l2(vec![0.0, 0.0]).is_err());
        assert!(normalize_l2(vec![]).is_err());
    }

    #[test]
    fn unload_helpers_handle_all_slots_safely() {
        let _ = unload_if_idle(Duration::ZERO);
        let _ = force_unload();
        assert!(!VISION_SLOT.is_loaded());
        assert!(!VISION_CPU_SLOT.is_loaded());
        assert!(!TEXT_SLOT.is_loaded());
        assert!(!is_loaded());
    }

    #[test]
    fn coreml_circuit_breaker_trips_and_resets_after_cooldown() {
        let before = coreml_circuit_trips();
        COREML_CIRCUIT_OPEN.store(false, Ordering::Relaxed);
        trip_coreml_circuit();
        assert_eq!(coreml_circuit_trips(), before + 1);
        assert!(coreml_circuit_is_open());
        let lock = COREML_CIRCUIT_OPENED_AT.get_or_init(|| Mutex::new(None));
        *lock.lock().unwrap() = Some(Instant::now() - COREML_CIRCUIT_COOLDOWN - Duration::from_secs(1));
        assert!(!coreml_circuit_is_open());
        assert_eq!(COREML_CONSECUTIVE_FULL_FAILS.load(Ordering::Relaxed), 0);
    }
}
