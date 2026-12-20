use anyhow::{anyhow, Context, Result};
use image::RgbImage;
use ort::{
    ep::{coreml, CoreML},
    session::Session,
};
use std::{
    path::{Path, PathBuf},
    sync::OnceLock,
};

pub use crate::onnx_faces::{detect_faces_and_embed, detect_faces_in_image, faces_available, FaceEmbedding};
pub use crate::onnx_yolox::{detect_objects, yolo_available, ObjectDetection};

static ONNX_RUNTIME: OnceLock<ort::environment::Environment> = OnceLock::new();

pub(crate) fn runtime() -> Result<&'static ort::environment::Environment> {
    if ONNX_RUNTIME.get().is_none() {
        let environment = ort::init()
            .build()
            .map_err(|error| anyhow!("初始化 ONNX Runtime/CoreML 失败: {error}"))?;
        let _ = ONNX_RUNTIME.set(environment);
    }
    Ok(ONNX_RUNTIME.get().expect("ONNX Runtime 环境已初始化"))
}

fn resolve_in_dir(dir: &Path, filename: &str) -> PathBuf {
    let direct = dir.join(filename);
    if direct.is_file() {
        return direct;
    }
    let nested = dir.join("models").join(filename);
    if nested.is_file() {
        return nested;
    }
    direct
}

pub(crate) fn resolved_model_dir() -> PathBuf {
    let normalize = |base: PathBuf| -> PathBuf {
        let nested = base.join("models");
        if !base.join("siglip2").is_dir()
            && !base.join("object_detection_yolox_2022nov.onnx").is_file()
            && (nested.join("siglip2").is_dir() || nested.join("object_detection_yolox_2022nov.onnx").is_file())
        {
            nested
        } else {
            base
        }
    };
    if let Some(dir) = crate::model_lifecycle::model_dir_override() {
        return normalize(dir);
    }
    if let Some(dir) = std::env::var_os("POTAGS_MODEL_DIR").map(PathBuf::from) {
        return normalize(dir);
    }
    if let Some(ext) = std::env::var_os("POTAGS_EXTENSIONS_DIR").map(PathBuf::from) {
        return normalize(ext.join("models"));
    }
    let local = Path::new(env!("CARGO_MANIFEST_DIR")).join("resources/models");
    if local.is_dir() {
        return local;
    }
    std::env::current_exe()
        .ok()
        .and_then(|path| path.parent().map(|parent| parent.join("resources/models")))
        .unwrap_or_else(|| PathBuf::from("resources/models"))
}

pub(crate) fn model_path(filename: &str) -> PathBuf {
    if let Some(directory) = crate::model_lifecycle::model_dir_override() {
        return resolve_in_dir(&directory, filename);
    }
    if let Some(directory) = std::env::var_os("POTAGS_MODEL_DIR").map(PathBuf::from) {
        return resolve_in_dir(&directory, filename);
    }
    if let Some(ext) = std::env::var_os("POTAGS_EXTENSIONS_DIR").map(PathBuf::from) {
        return resolve_in_dir(&ext.join("models"), filename);
    }
    let local = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("resources/models")
        .join(filename);
    if local.is_file() {
        return local;
    }
    std::env::current_exe()
        .ok()
        .and_then(|path| path.parent().map(|parent| parent.join("resources/models")))
        .unwrap_or_else(|| PathBuf::from("resources/models"))
        .join(filename)
}

pub fn models_health_json() -> serde_json::Value {
    let cfg = crate::model_lifecycle::runtime_performance_config();
    let dir = resolved_model_dir();
    let sig_installed = crate::siglip2::vision_installed() && crate::siglip2::text_installed();
    serde_json::json!({
        "model_dir": dir.to_string_lossy(),
        "packs": {
            "yolox": {
                "installed": crate::onnx_yolox::yolo_installed(),
                "enabled": cfg.enable_yolox,
                "available": crate::onnx_yolox::yolo_available(),
                "loaded": crate::onnx_yolox::is_loaded(),
            },
            "faces": {
                "installed": crate::onnx_faces::faces_installed(),
                "enabled": cfg.enable_faces,
                "available": crate::onnx_faces::faces_available(),
                "loaded": crate::onnx_faces::is_loaded(),
            },
            "siglip2": {
                "installed": sig_installed,
                "enabled": cfg.enable_siglip2,
                "available": crate::siglip2::vision_available() && crate::siglip2::text_available(),
                "loaded": crate::siglip2::is_loaded(),
            },
            "nsfw": {
                "installed": crate::onnx_nsfw::nsfw_installed(),
                "enabled": cfg.enable_nsfw,
                "available": crate::onnx_nsfw::nsfw_available(),
                "loaded": crate::onnx_nsfw::is_loaded(),
            }
        }
    })
}

pub(crate) fn load_coreml_session(path: &Path, model_name: &str) -> Result<(Session, String)> {
    let mut builder =
        Session::builder(runtime()?).map_err(|error| anyhow!(error.to_string()))?;
    builder = builder
        .with_intra_threads(2)
        .map_err(|error| anyhow!(error.to_string()))?
        .with_inter_threads(1)
        .map_err(|error| anyhow!(error.to_string()))?;
    let cache_dir = std::env::var_os("ORT_CACHE_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| resolved_model_dir().join("ort-cache"));
    let _ = std::fs::create_dir_all(&cache_dir);
    let provider = CoreML::default()
        .with_compute_units(coreml::ComputeUnits::All)
        .with_model_cache_dir(cache_dir.to_string_lossy().as_ref())
        .build();
    builder = builder
        .with_execution_providers([provider])
        .map_err(|error| anyhow!(error.to_string()))?;
    let session = builder
        .commit_from_file(path)
        .with_context(|| format!("载入 {model_name} 模型失败: {}", path.display()))?;
    let input_name = session
        .inputs()
        .first()
        .ok_or_else(|| anyhow!("{model_name} 模型缺少输入"))?
        .name()
        .to_string();
    Ok((session, input_name))
}

/// 统一 224x224 ViT Bicubic (CatmullRom) 归一化预处理，供 SigLIP2 与 Falconsai NSFW 共享复用，避免重复缩放与拷贝。
pub(crate) fn preprocess_vit_224(preview: &RgbImage) -> Vec<f32> {
    const SIZE: u32 = 224;
    let resized = image::imageops::resize(preview, SIZE, SIZE, image::imageops::FilterType::CatmullRom);
    let plane = (SIZE * SIZE) as usize;
    let mut input = vec![0.0f32; plane * 3];
    for (x, y, pixel) in resized.enumerate_pixels() {
        let idx = y as usize * SIZE as usize + x as usize;
        input[idx] = pixel[0] as f32 / 127.5 - 1.0;
        input[plane + idx] = pixel[1] as f32 / 127.5 - 1.0;
        input[2 * plane + idx] = pixel[2] as f32 / 127.5 - 1.0;
    }
    input
}

pub(crate) fn planar_tensor(
    image: &RgbImage,
    width: u32,
    height: u32,
    fill: f32,
    bgr: bool,
) -> Vec<f32> {
    let plane_size = (width * height) as usize;
    let mut tensor = vec![fill; plane_size * 3];
    for (x, y, pixel) in image.enumerate_pixels() {
        let index = y as usize * width as usize + x as usize;
        let channels = if bgr {
            [pixel[2], pixel[1], pixel[0]]
        } else {
            [pixel[0], pixel[1], pixel[2]]
        };
        for channel in 0..3 {
            tensor[channel * plane_size + index] = channels[channel] as f32;
        }
    }
    tensor
}
