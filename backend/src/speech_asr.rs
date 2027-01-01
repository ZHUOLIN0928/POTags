use crate::{scheduler::upsert_signal, semantic_tags::rebuild_asset_tags_fts};
use anyhow::{anyhow, Result};
use rusqlite::{params, Transaction};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::Path;

#[cfg(target_os = "macos")]
use std::ffi::{c_char, CString};

const MAX_ASR_JSON_BYTES: usize = 2 * 1024 * 1024;
const SEGMENT_PAUSE_GAP_MS: u64 = 700;
const SEGMENT_MAX_SPAN_MS: u64 = 10_000;
const MAX_VIDEO_ASR_DURATION_MS: u64 = 15 * 60 * 1000;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct TranscriptSegment {
    pub start_ms: u64,
    pub end_ms: u64,
    pub text: String,
    pub confidence: f32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VideoTranscript {
    pub status: String,
    pub locale: String,
    pub engine: String,
    pub full_text: String,
    pub segments: Vec<TranscriptSegment>,
}

#[derive(Debug, Clone, Serialize)]
pub struct SpeechCapability {
    pub auth_status: &'static str,
    pub on_device_locales: Vec<&'static str>,
}

#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn potags_speech_auth_status() -> i32;
    fn potags_speech_on_device_ready(locale_id: *const c_char) -> bool;
    fn potags_speech_transcribe_file_json(
        path: *const c_char, locale_id: *const c_char, timeout_sec: u32, out_buf: *mut c_char, out_cap: usize,
    ) -> i64;
}

/// 探测本机 Apple Speech 离线识别就绪状态（绝不主动触发无 Info.plist 的 TCC 弹窗崩溃）。
pub fn probe_speech_capability() -> SpeechCapability {
    #[cfg(target_os = "macos")]
    {
        let auth_status = match unsafe { potags_speech_auth_status() } {
            3 => "authorized",
            1 => "denied",
            2 => "restricted",
            _ => "not_determined",
        };
        let on_device_locales = ["zh-CN", "en-US", "ja-JP"]
            .into_iter()
            .filter(|lid| CString::new(*lid).is_ok_and(|c| unsafe { potags_speech_on_device_ready(c.as_ptr()) }))
            .collect();
        SpeechCapability { auth_status, on_device_locales }
    }
    #[cfg(not(target_os = "macos"))]
    {
        SpeechCapability { auth_status: "unsupported", on_device_locales: Vec::new() }
    }
}

/// 尝试对含音轨的视频执行 Apple 原生纯离线语音转文字（`SFSpeechRecognizer` `requiresOnDeviceRecognition=true`）。
pub fn transcribe_video_offline(path: &Path, duration_ms: u64, has_audio_activity: bool) -> VideoTranscript {
    if !has_audio_activity {
        return empty_transcript("no_audio_activity", "zh-CN");
    }
    if duration_ms > MAX_VIDEO_ASR_DURATION_MS {
        return empty_transcript("skipped_too_long", "zh-CN");
    }
    #[cfg(target_os = "macos")]
    {
        let cap = probe_speech_capability();
        if cap.auth_status != "authorized" {
            let st = if cap.auth_status == "not_determined" { "permission_required" } else { cap.auth_status };
            return empty_transcript(st, cap.on_device_locales.first().copied().unwrap_or("zh-CN"));
        }
        let Some(&primary_locale) = cap.on_device_locales.first() else {
            return empty_transcript("on_device_model_unavailable", "zh-CN");
        };
        let Ok(cpath) = CString::new(path.as_os_str().as_encoded_bytes()) else {
            return empty_transcript("invalid_path", primary_locale);
        };
        // 按视频时长自适应超时（30s..300s），避免 >1-2 分钟视频在 25s 硬截断下误判 no_speech_detected
        let timeout_sec = ((duration_ms as f64 / 1000.0) * 0.6).round().clamp(30.0, 300.0) as u32;
        let run_locale = |loc: &str| -> VideoTranscript {
            let Ok(cloc) = CString::new(loc) else {
                return empty_transcript("invalid_path", loc);
            };
            let mut buf = vec![0u8; MAX_ASR_JSON_BYTES];
            let written = unsafe {
                potags_speech_transcribe_file_json(
                    cpath.as_ptr(),
                    cloc.as_ptr(),
                    timeout_sec,
                    buf.as_mut_ptr() as *mut c_char,
                    buf.len(),
                )
            };
            match written {
                -1 => empty_transcript("permission_required", loc),
                -2 => empty_transcript("on_device_model_unavailable", loc),
                -3 => empty_transcript("asr_error", loc),
                -4 => empty_transcript("timeout", loc),
                -5 => empty_transcript("buffer_overflow", loc),
                w if w < 0 => empty_transcript("asr_error", loc),
                0 => empty_transcript("no_speech_detected", loc),
                w => {
                    if let Ok(raw) = serde_json::from_slice::<RawSpeechJson>(&buf[..w as usize]) {
                        let segments = group_word_segments(&raw.words, &raw.full_text);
                        let trimmed = raw.full_text.trim().to_string();
                        let status = if trimmed.is_empty() { "no_speech_detected" } else { "completed" };
                        return VideoTranscript {
                            status: status.to_string(),
                            locale: raw.locale,
                            engine: "apple_speech_on_device".to_string(),
                            full_text: trimmed,
                            segments,
                        };
                    }
                    empty_transcript("parse_failed", loc)
                }
            }
        };

        let first = run_locale(primary_locale);
        let mut best = first.clone();
        // 若主语言（如 zh-CN）未识别到文本、置信度偏低或出现混杂/外语脚本（如日文假名乱码），
        // 依次探测所有已安装的离线语言（en-US / ja-JP 等）并按质量打分择优，最后严格丢弃乱码幻觉。
        if should_try_fallback(&first, primary_locale) {
            for &alt_locale in &cap.on_device_locales {
                if alt_locale == primary_locale {
                    continue;
                }
                let candidate = run_locale(alt_locale);
                if prefer_fallback_transcript(&best, &candidate) {
                    best = candidate;
                }
            }
        }
        sanitize_or_reject_transcript(best)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        empty_transcript("unsupported", "zh-CN")
    }
}

fn transcript_avg_conf(t: &VideoTranscript) -> f32 {
    if t.segments.is_empty() { 0.0 } else { t.segments.iter().map(|s| s.confidence).sum::<f32>() / t.segments.len() as f32 }
}

fn segment_has_foreign_script_for_locale(text: &str, locale: &str) -> bool {
    let lower = locale.to_ascii_lowercase();
    let has_kana = text.chars().any(|c| matches!(c, '\u{3040}'..='\u{30ff}'));
    let has_hangul = text.chars().any(|c| matches!(c, '\u{ac00}'..='\u{d7af}'));
    if lower.starts_with("zh") || lower.starts_with("en") {
        has_kana || has_hangul
    } else if lower.starts_with("ja") {
        has_hangul
    } else {
        false
    }
}

fn looks_garbled_or_mixed(t: &VideoTranscript) -> bool {
    let ascii_alpha = t.full_text.chars().filter(|c| c.is_ascii_alphabetic()).count();
    let has_cjk = t.full_text.chars().any(|c| matches!(c, '\u{4e00}'..='\u{9fff}'));
    let has_foreign = segment_has_foreign_script_for_locale(&t.full_text, &t.locale);
    let low_conf_majority = !t.segments.is_empty()
        && t.segments.iter().filter(|s| s.confidence < 0.48).count() * 2 > t.segments.len();
    has_foreign || (t.locale.starts_with("zh") && ascii_alpha >= 2 && has_cjk) || low_conf_majority
}

fn should_try_fallback(first: &VideoTranscript, primary_locale: &str) -> bool {
    first.status == "no_speech_detected"
        || (first.status == "completed"
            && (transcript_avg_conf(first) < 0.58 || first.full_text.is_ascii()
                || (primary_locale.starts_with("zh") && looks_garbled_or_mixed(first))))
}

fn prefer_fallback_transcript(current: &VideoTranscript, candidate: &VideoTranscript) -> bool {
    if candidate.status != "completed" { return false; }
    let (c1, c2) = (transcript_avg_conf(current), transcript_avg_conf(candidate));
    let (g1, g2) = (looks_garbled_or_mixed(current), looks_garbled_or_mixed(candidate));
    if g1 && !g2 && c2 >= 0.42 {
        return true;
    }
    if !g1 && g2 {
        return false;
    }
    current.status != "completed"
        || c2 > c1 + 0.03
        || (current.full_text.is_ascii() && candidate.locale.starts_with("en") && c2 >= c1)
}

/// 过滤明显幻觉段；若清洗后已无有效内容或整体仍是低置信混杂乱码，直接置为 no_speech_detected 绝不入库污染检索与 UI。
fn sanitize_or_reject_transcript(mut t: VideoTranscript) -> VideoTranscript {
    if t.status != "completed" {
        return t;
    }
    t.segments.retain(|s| {
        let trimmed = s.text.trim();
        !trimmed.is_empty()
            && s.confidence >= 0.40
            && !segment_has_foreign_script_for_locale(trimmed, &t.locale)
    });
    if t.segments.is_empty() {
        return empty_transcript("no_speech_detected", &t.locale);
    }
    t.full_text = t.segments.iter().map(|s| s.text.trim()).collect::<Vec<_>>().join(" ");
    if segment_has_foreign_script_for_locale(&t.full_text, &t.locale)
        || (transcript_avg_conf(&t) < 0.44 && t.segments.len() <= 2)
    {
        return empty_transcript("no_speech_detected", &t.locale);
    }
    t
}

#[derive(Deserialize)]
struct RawSpeechJson {
    locale: String,
    full_text: String,
    #[serde(default)]
    words: Vec<TranscriptSegment>,
}

/// 将逐词时间戳聚合为适合时间轴展示与秒级跳转的语义短句分段（按停顿 >700ms 或单段 >10s 切分）。
pub fn group_word_segments(words: &[TranscriptSegment], fallback_full_text: &str) -> Vec<TranscriptSegment> {
    if words.is_empty() {
        let trimmed = fallback_full_text.trim();
        return if trimmed.is_empty() {
            Vec::new()
        } else {
            vec![TranscriptSegment { start_ms: 0, end_ms: 0, text: trimmed.to_string(), confidence: 0.8 }]
        };
    }
    let (mut out, mut parts, mut conf_sum, mut conf_cnt) = (Vec::new(), Vec::new(), 0.0f32, 0usize);
    let (mut cur_start, mut cur_end) = (words[0].start_ms, words[0].end_ms);
    for w in words {
        let token = w.text.trim();
        if token.is_empty() {
            continue;
        }
        let split_now = !parts.is_empty()
            && (w.start_ms.saturating_sub(cur_end) >= SEGMENT_PAUSE_GAP_MS
                || w.end_ms.saturating_sub(cur_start) >= SEGMENT_MAX_SPAN_MS);
        if split_now {
            out.push(TranscriptSegment {
                start_ms: cur_start,
                end_ms: cur_end,
                text: join_tokens(&parts),
                confidence: if conf_cnt > 0 { conf_sum / conf_cnt as f32 } else { 0.0 },
            });
            parts.clear();
            conf_sum = 0.0;
            conf_cnt = 0;
            cur_start = w.start_ms;
        }
        parts.push(token.to_string());
        cur_end = cur_end.max(w.end_ms);
        conf_sum += w.confidence;
        conf_cnt += 1;
    }
    if !parts.is_empty() {
        out.push(TranscriptSegment {
            start_ms: cur_start,
            end_ms: cur_end,
            text: join_tokens(&parts),
            confidence: if conf_cnt > 0 { conf_sum / conf_cnt as f32 } else { 0.0 },
        });
    }
    out
}

fn join_tokens(parts: &[String]) -> String {
    let mut out = String::new();
    for p in parts {
        if !out.is_empty()
            && out.chars().last().is_some_and(|c| c.is_ascii_alphanumeric())
            && p.chars().next().is_some_and(|c| c.is_ascii_alphanumeric())
        {
            out.push(' ');
        }
        out.push_str(p);
    }
    out
}

pub(crate) fn empty_transcript(status: &str, locale: &str) -> VideoTranscript {
    VideoTranscript {
        status: status.to_string(),
        locale: locale.to_string(),
        engine: "apple_speech_on_device".to_string(),
        full_text: String::new(),
        segments: Vec::new(),
    }
}

/// 统一落盘视频语音转写分段（本地 Apple Speech 自动提取与 Swift 客户端 `potags_video_asr` 回写复用同一套表与 FTS5 索引）。
pub fn persist_video_transcript(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    transcript: &VideoTranscript,
    now: &str,
) -> Result<()> {
    // A failed background refresh is not a request to erase a previous transcript.
    // The timeline records the current attempt. Keep the last usable text and
    // jump targets (including text-only client submissions) until a replacement.
    if transcript.status != "completed"
        && transcript.full_text.trim().is_empty()
        && transcript.segments.is_empty()
        && tx.query_row(
            "SELECT EXISTS (SELECT 1 FROM analysis_video_transcripts WHERE asset_id = ?1)
                 OR EXISTS (SELECT 1 FROM asset_signals WHERE asset_id = ?1
                            AND extractor_name = 'potags_video_asr' AND trim(text_summary) <> '')",
            [asset_id],
            |row| row.get::<_, bool>(0),
        )?
    {
        return rebuild_asset_tags_fts(tx, asset_id);
    }
    tx.execute("DELETE FROM analysis_video_transcripts WHERE asset_id = ?1", [asset_id])?;
    for (idx, seg) in transcript.segments.iter().enumerate() {
        tx.execute(
            "INSERT INTO analysis_video_transcripts(
                asset_id, segment_idx, library_id, start_ms, end_ms,
                text, confidence, locale, engine, updated_at
             ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![
                asset_id, idx as i64, library_id, seg.start_ms as i64, seg.end_ms as i64,
                seg.text, seg.confidence as f64, transcript.locale, transcript.engine, now
            ],
        )?;
    }
    let avg_conf = if transcript.segments.is_empty() {
        0.0
    } else {
        transcript.segments.iter().map(|s| s.confidence).sum::<f32>() / transcript.segments.len() as f32
    };
    let payload = json!({
        "status": transcript.status, "locale": transcript.locale, "engine": transcript.engine,
        "full_text": transcript.full_text, "segment_count": transcript.segments.len(), "segments": transcript.segments,
    });
    upsert_signal(
        tx, &format!("signal-{asset_id}-video-asr"), asset_id, "exif_extended",
        "potags_video_asr", "1", Some(avg_conf), Some(&transcript.full_text), &payload.to_string(), now,
    )?;
    rebuild_asset_tags_fts(tx, asset_id)
}

/// 处理前端（持有系统 `Info.plist` 语音权限的 Swift App）通过 `assets.upsert_signal(extractor_name="potags_video_asr")` 回写的离线字幕分段。
pub fn apply_video_asr_signal(
    tx: &Transaction<'_>,
    asset_id: &str,
    payload: &Value,
    now: &str,
) -> Result<Value> {
    let library_id: String = tx.query_row(
        "SELECT origin_library_id FROM logical_assets WHERE asset_id = ?1",
        [asset_id],
        |r| r.get(0),
    )?;
    let locale = payload.get("locale").and_then(Value::as_str).unwrap_or("zh-CN").to_string();
    let engine = payload.get("engine").and_then(Value::as_str).unwrap_or("apple_speech_on_device").to_string();
    let segments: Vec<TranscriptSegment> = payload
        .get("segments")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(|item| serde_json::from_value::<TranscriptSegment>(item.clone()).ok())
                .filter(|s| !s.text.trim().is_empty())
                .collect()
        })
        .unwrap_or_default();
    let full_text = payload
        .get("full_text")
        .and_then(Value::as_str)
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| segments.iter().map(|s| s.text.as_str()).collect::<Vec<_>>().join(" "));
    if full_text.is_empty() && segments.is_empty() {
        return Err(anyhow!("INVALID_PARAMS"));
    }
    let transcript = VideoTranscript { status: "completed".to_string(), locale, engine, full_text, segments };
    persist_video_transcript(tx, &library_id, asset_id, &transcript, now)?;
    Ok(json!({
        "status": transcript.status,
        "segment_count": transcript.segments.len(),
        "full_text": transcript.full_text
    }))
}

mod video_matches;

pub use video_matches::{best_matching_transcript_segment, resolve_video_matched_segment};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn groups_word_timings_into_pause_delimited_phrases() {
        let words = vec![
            TranscriptSegment { start_ms: 200, end_ms: 500, text: "今天".into(), confidence: 0.9 },
            TranscriptSegment { start_ms: 520, end_ms: 900, text: "江边骑行".into(), confidence: 0.95 },
            TranscriptSegment { start_ms: 2100, end_ms: 2600, text: "风景超棒".into(), confidence: 0.92 },
        ];
        let grouped = group_word_segments(&words, "");
        assert_eq!(grouped.len(), 2);
        assert_eq!(grouped[0].text, "今天江边骑行");
        assert_eq!((grouped[0].start_ms, grouped[0].end_ms), (200, 900));
        assert_eq!(grouped[1].text, "风景超棒");
        assert_eq!((grouped[1].start_ms, grouped[1].end_ms), (2100, 2600));
    }

    #[test]
    fn speech_probe_is_tcc_safe_without_crashing() {
        let cap = probe_speech_capability();
        assert!(!cap.auth_status.is_empty());
    }

    #[test]
    fn speech_fallback_detects_low_conf_and_mixed_scripts() {
        let low = VideoTranscript {
            status: "completed".into(),
            locale: "zh-CN".into(),
            engine: "apple_speech_on_device".into(),
            full_text: "测试文本".into(),
            segments: vec![TranscriptSegment { start_ms: 0, end_ms: 500, text: "测试".into(), confidence: 0.42 }],
        };
        let mixed = VideoTranscript {
            status: "completed".into(),
            locale: "zh-CN".into(),
            engine: "apple_speech_on_device".into(),
            full_text: "你好 world テスト".into(),
            segments: vec![TranscriptSegment { start_ms: 0, end_ms: 500, text: "你好 world".into(), confidence: 0.72 }],
        };
        let clean_en = VideoTranscript {
            status: "completed".into(),
            locale: "en-US".into(),
            engine: "apple_speech_on_device".into(),
            full_text: "Hello world".into(),
            segments: vec![TranscriptSegment { start_ms: 0, end_ms: 500, text: "Hello world".into(), confidence: 0.85 }],
        };
        assert!(should_try_fallback(&low, "zh-CN"));
        assert!(should_try_fallback(&mixed, "zh-CN"));
        assert!(!should_try_fallback(&empty_transcript("asr_error", "zh-CN"), "zh-CN"));
        assert!(prefer_fallback_transcript(&low, &clean_en));
        assert!(prefer_fallback_transcript(&mixed, &clean_en));
    }
}
