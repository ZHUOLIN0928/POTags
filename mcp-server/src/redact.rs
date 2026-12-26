use anyhow::{anyhow, Result};
use serde_json::{json, Value};

const REDACTED_PATH_KEYS: &[&str] = &[
    "primary_abs_path",
    "root_abs_path",
    "abs_path",
    "path",
    "thumb_rel_path",
    "preview_path",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SafetyFilterMode {
    Strict,
    Moderate,
    Off,
}

pub fn parse_safety_filter_mode(args: &Value) -> Result<SafetyFilterMode> {
    let Some(raw) = args.get("safety_filter_mode") else {
        return Ok(SafetyFilterMode::Strict);
    };
    if raw.is_null() {
        return Ok(SafetyFilterMode::Strict);
    }
    let Some(text) = raw.as_str() else {
        return Err(anyhow!("INVALID_PARAMS"));
    };
    let norm = text.trim().to_ascii_lowercase();
    if norm.is_empty() || norm == "strict" {
        Ok(SafetyFilterMode::Strict)
    } else if norm == "moderate" {
        Ok(SafetyFilterMode::Moderate)
    } else if norm == "off" {
        Ok(SafetyFilterMode::Off)
    } else {
        Err(anyhow!("INVALID_PARAMS"))
    }
}

/// Evaluates whether a `potags_privacy_guard` `payload_json` blocks exposure under `mode`.
pub fn is_privacy_guard_blocked(payload: &Value, mode: SafetyFilterMode) -> bool {
    if mode == SafetyFilterMode::Off {
        return false;
    }
    let user_reviewed_safe = payload
        .get("user_reviewed_safe")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let suggest_vault = payload
        .get("suggest_vault")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let has_sensitive_id = payload
        .get("has_sensitive_id")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let nsfw_level = payload
        .get("nsfw_level")
        .and_then(Value::as_str)
        .unwrap_or("safe");
    let nsfw_score = payload
        .get("nsfw_score")
        .and_then(Value::as_f64)
        .unwrap_or(0.0);

    match mode {
        SafetyFilterMode::Off => false,
        SafetyFilterMode::Strict => {
            suggest_vault
                || (!user_reviewed_safe
                    && (has_sensitive_id
                        || matches!(nsfw_level, "explicit" | "suggestive")
                        || nsfw_score >= 0.72))
        }
        SafetyFilterMode::Moderate => {
            if user_reviewed_safe && !suggest_vault {
                return false;
            }
            nsfw_level == "explicit" || nsfw_score >= 0.88
        }
    }
}

/// Checks an unredacted `asset_detail` payload against vault visibility and `safety_filter_mode`.
pub fn asset_detail_blocked(detail: &Value, mode: SafetyFilterMode) -> bool {
    let top_vault = detail
        .get("vault_state")
        .and_then(Value::as_str)
        .is_some_and(|v| v != "none");
    let nested_vault = detail
        .pointer("/asset/vault_state")
        .and_then(Value::as_str)
        .is_some_and(|v| v != "none");
    if top_vault || nested_vault {
        return true;
    }
    if mode == SafetyFilterMode::Off {
        return false;
    }
    detail
        .get("signals")
        .and_then(Value::as_array)
        .is_some_and(|signals| {
            signals.iter().any(|signal| {
                signal.get("extractor_name").and_then(Value::as_str)
                    == Some("potags_privacy_guard")
                    && signal
                        .get("payload_json")
                        .is_some_and(|payload| is_privacy_guard_blocked(payload, mode))
            })
        })
}

// A hit can reference speech or OCR from a local recording. Never forward its
// raw snippet, paths or nested payloads to an external tool consumer.
pub fn public_video_jump(hit: &Value) -> Option<Value> {
    let source = hit["source"].as_str()?;
    if !matches!(source, "asr_transcript" | "video_ocr_object" | "video_semantic") {
        return None;
    }
    let start = hit["start_ms"].as_u64()?;
    let end = hit["end_ms"].as_u64()?;
    if end < start {
        return None;
    }
    let mut out = json!({ "start_ms": start, "end_ms": end, "source": source });
    if let Some(seek) = hit["seek_ms"].as_u64().filter(|ms| (start..=end).contains(ms)) {
        out["seek_ms"] = json!(seek);
    }
    if let Some(score) = hit["score"].as_f64() {
        out["score"] = json!(score);
    }
    Some(out)
}

/// Recursively strips host path keys from every object/array in the JSON tree.
pub fn strip_sensitive_paths(value: &mut Value) {
    match value {
        Value::Object(map) => {
            for key in REDACTED_PATH_KEYS {
                map.remove(*key);
            }
            for child in map.values_mut() {
                strip_sensitive_paths(child);
            }
        }
        Value::Array(items) => {
            for item in items {
                strip_sensitive_paths(item);
            }
        }
        _ => {}
    }
}

pub fn redact(mut asset: Value) -> Value {
    if let Some(object) = asset.as_object_mut() {
        if let Some(hit) = object
            .remove("matched_segment")
            .as_ref()
            .and_then(public_video_jump)
        {
            object.insert("matched_segment".into(), hit);
        }
        if let Some(Value::Array(hits)) = object.remove("matched_segments") {
            let jumps = hits.iter().filter_map(public_video_jump).take(5).collect();
            object.insert("matched_segments".into(), Value::Array(jumps));
        }
        if let Some(files) = object.get_mut("files").and_then(Value::as_array_mut) {
            for file in files {
                if let Some(file_obj) = file.as_object_mut() {
                    let id = file_obj
                        .get("file_id")
                        .and_then(Value::as_str)
                        .unwrap_or_default()
                        .to_string();
                    file_obj.remove("root_id");
                    file_obj.insert("rel_path".into(), json!(format!("asset://{id}")));
                }
            }
        }
        if let Some(detail) = object.get_mut("asset") {
            *detail = redact(detail.take());
        }
        if let Some(signals) = object.get_mut("signals").and_then(Value::as_array_mut) {
            signals.retain(|signal| {
                matches!(
                    signal["signal_type"].as_str(),
                    Some(
                        "ocr_text"
                            | "c2pa_manifest"
                            | "ai_provenance"
                            | "exif_extended"
                            | "quality_score"
                            | "aesthetic_score"
                    )
                ) && !matches!(
                    signal["extractor_name"].as_str(),
                    Some("potags-analysis-v2" | "potags_privacy_guard")
                )
            });
            for signal in signals {
                if let Some(signal_obj) = signal.as_object_mut() {
                    signal_obj.remove("payload_json");
                    if signal_obj.get("extractor_name").and_then(Value::as_str)
                        == Some("user_tags")
                    {
                        signal_obj.remove("text_summary");
                    }
                }
            }
        }
    }
    strip_sensitive_paths(&mut asset);
    asset
}

pub fn redact_albums(mut albums: Value) -> Value {
    strip_sensitive_paths(&mut albums);
    albums
}
