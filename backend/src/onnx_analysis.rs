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

pub use crate::onnx_faces::{detect_faces_and_embed, faces_available, FaceEmbedding};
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

pub(crate) fn model_path(filename: &str) -> PathBuf {
    if let Some(directory) = std::env::var_os("POTAGS_MODEL_DIR").map(PathBuf::from) {
        return directory.join(filename);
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

pub(crate) fn load_coreml_session(path: &Path, model_name: &str) -> Result<(Session, String)> {
    let mut builder =
        Session::builder(runtime()?).map_err(|error| anyhow!(error.to_string()))?;
    builder = builder
        .with_intra_threads(2)
        .map_err(|error| anyhow!(error.to_string()))?;
    let provider = CoreML::default()
        .with_compute_units(coreml::ComputeUnits::All)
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
