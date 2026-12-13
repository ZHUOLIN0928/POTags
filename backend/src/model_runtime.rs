use anyhow::{Context, Result};
use coreml_native::{ComputeUnits, Model};
use serde::Serialize;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Serialize)]
pub struct CoreMLFeatureInfo { pub name: String, pub feature_type: String, pub shape: Option<Vec<usize>>, pub data_type: Option<String> }

#[derive(Debug, Clone, Serialize)]
pub struct CoreMLModelInfo { pub path: PathBuf, pub inputs: Vec<CoreMLFeatureInfo>, pub outputs: Vec<CoreMLFeatureInfo>, pub compute_units: String }

/// CoreML runtime wrapper. YOLO and MobileFaceNet are loaded as compiled `.mlmodelc`
/// bundles and run with CPU + GPU + ANE through the same interface.
pub struct CoreMLModelRuntime { model: Model, info: CoreMLModelInfo }

impl CoreMLModelRuntime {
    pub fn load(path: impl AsRef<Path>) -> Result<Self> {
        let path = path.as_ref().to_path_buf();
        let model = Model::load(&path, ComputeUnits::All).with_context(|| format!("加载 CoreML 模型失败: {}", path.display()))?;
        let inputs = model.inputs().into_iter().map(feature_info).collect();
        let outputs = model.outputs().into_iter().map(feature_info).collect();
        Ok(Self { model, info: CoreMLModelInfo { path, inputs, outputs, compute_units: ComputeUnits::All.to_string() } })
    }

    pub fn info(&self) -> &CoreMLModelInfo { &self.info }
    pub fn model(&self) -> &Model { &self.model }
}

fn feature_info(feature: coreml_native::FeatureDescription) -> CoreMLFeatureInfo {
    CoreMLFeatureInfo { name: feature.name().to_string(), feature_type: feature.feature_type().to_string(), shape: feature.shape().map(|shape| shape.to_vec()), data_type: feature.data_type().map(|value| format!("{value:?}")) }
}
