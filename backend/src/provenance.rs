use anyhow::Result;
use c2pa::{Reader, ValidationState};
use serde::Serialize;
use std::path::Path;

#[derive(Debug, Clone, Serialize, Default)]
pub struct C2paVerification {
    pub digital_sources: Vec<String>,
    pub has_manifest: bool,
    pub embedded: bool,
    pub validation_state: Option<String>,
    pub claim_generator: Option<String>,
    pub title: Option<String>,
    pub validation_status: Vec<String>,
}

pub fn verify_c2pa(path: impl AsRef<Path>) -> Result<C2paVerification> {
    let reader = match Reader::default().with_file(path) {
        Ok(reader) => reader,
        Err(c2pa::Error::JumbfNotFound | c2pa::Error::UnsupportedType) => return Ok(C2paVerification { digital_sources:vec![], has_manifest: false, embedded: false, validation_state: None, claim_generator: None, title: None, validation_status: Vec::new() }),
        Err(error)=>return Err(error.into()),
    };
    let manifest = reader.active_manifest();
    let claim_generator = manifest.map(|m| m.claim_generator_info.as_ref().into_iter().flatten().map(|i| i.name.clone()).collect::<Vec<_>>().join(", ")).filter(|s| !s.is_empty());
    let title = manifest.and_then(|m| m.title().map(str::to_string));
    let validation_status = reader.validation_status().unwrap_or_default().iter().map(|s| format!("{}: {}", s.code(), s.explanation().unwrap_or_default())).collect();
    let state = reader.validation_state();
    let mut digital_sources=Vec::new();
    for assertion in manifest.into_iter().flat_map(|m|m.assertions()){
        if assertion.label().starts_with("c2pa.actions"){
            if let Some(actions)=assertion.value().ok().and_then(|v|v["actions"].as_array()){
                for action in actions{
                    if let Some(source)=action["digitalSourceType"].as_str(){digital_sources.push(source.to_owned());}
                }
            }
        }
    }
    Ok(C2paVerification {
        digital_sources,
        has_manifest: manifest.is_some(),
        embedded: reader.is_embedded(),
        validation_state: manifest.map(|_| match state { ValidationState::Trusted => "trusted", ValidationState::Valid => "valid", ValidationState::Invalid => "invalid" }.to_string()),
        claim_generator,
        title,
        validation_status,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn ordinary_file_is_not_reported_as_verified_c2pa() {
        let dir = tempfile::tempdir().unwrap(); let path = dir.path().join("plain.jpg"); image::RgbImage::new(40,40).save(&path).unwrap();
        let result = verify_c2pa(path).unwrap(); assert!(!result.has_manifest); assert_eq!(result.validation_state, None);
    }
}
