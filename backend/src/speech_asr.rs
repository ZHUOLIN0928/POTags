use crate::{scheduler::upsert_signal, semantic_tags::rebuild_asset_tags_fts};
use anyhow::{anyhow, Result};
use rusqlite::{params, Connection, Transaction};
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
        let on_device_locales = ["zh-CN", "en-US"]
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
        // 若主语言（如 zh-CN）未识别到文本、置信度偏低或输出以英文 ASCII 为主，且备选语言（如 en-US）就绪，自动双语回退择优
        let avg_conf = |t: &VideoTranscript| -> f32 {
            if t.segments.is_empty() {
                0.0
            } else {
                t.segments.iter().map(|s| s.confidence).sum::<f32>() / t.segments.len() as f32
            }
        };
        let need_fallback = first.status == "no_speech_detected"
            || (first.status == "completed" && (avg_conf(&first) < 0.35 || first.full_text.is_ascii()));
        if need_fallback && cap.on_device_locales.len() > 1 {
            let alt_locale = cap.on_device_locales[1];
            let second = run_locale(alt_locale);
            if second.status == "completed"
                && (first.status != "completed"
                    || avg_conf(&second) > avg_conf(&first) + 0.05
                    || second.full_text.chars().count() > first.full_text.chars().count() + 6)
            {
                return second;
            }
        }
        first
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        empty_transcript("unsupported", "zh-CN")
    }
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

fn strip_punct_lower(text: &str) -> String {
    text.chars()
        .filter(|c| c.is_alphanumeric() || c.is_whitespace())
        .flat_map(char::to_lowercase)
        .collect()
}

fn query_match_terms(query: &str) -> Vec<String> {
    let mut terms = Vec::new();
    for raw in query.split_whitespace() {
        let cleaned = strip_punct_lower(raw);
        let t = cleaned.trim();
        if t.is_empty() {
            continue;
        }
        terms.push(t.to_string());
        let cjk: Vec<char> = t.chars().filter(|c| ('\u{4E00}'..='\u{9FFF}').contains(c)).collect();
        if cjk.len() >= 4 && cjk.len() == t.chars().count() {
            for win in cjk.windows(2).take(8) {
                let bg: String = win.iter().collect();
                if !terms.contains(&bg) {
                    terms.push(bg);
                }
            }
        }
    }
    terms
}

/// 根据台词关键词在 `analysis_video_transcripts` 中定位最匹配的秒级跳转区间 `[start_ms, end_ms]`（自动去标点并支持无空格中文）。
pub fn best_matching_transcript_segment(
    conn: &Connection,
    asset_id: &str,
    query: &str,
) -> Result<Option<TranscriptSegment>> {
    let terms = query_match_terms(query);
    if terms.is_empty() {
        return Ok(None);
    }
    let mut stmt = conn.prepare(
        "SELECT start_ms, end_ms, text, confidence
         FROM analysis_video_transcripts WHERE asset_id = ?1 ORDER BY segment_idx ASC",
    )?;
    let mut best: Option<(usize, TranscriptSegment)> = None;
    let mut rows = stmt.query([asset_id])?;
    while let Some(row) = rows.next()? {
        let seg = TranscriptSegment {
            start_ms: row.get::<_, i64>(0)?.max(0) as u64,
            end_ms: row.get::<_, i64>(1)?.max(0) as u64,
            text: row.get(2)?,
            confidence: row.get::<_, f64>(3)? as f32,
        };
        let norm = strip_punct_lower(&seg.text);
        let compact: String = norm.chars().filter(|c| !c.is_whitespace()).collect();
        let hits = terms
            .iter()
            .filter(|t| norm.contains(t.as_str()) || compact.contains(t.as_str()))
            .count();
        if hits > 0 && best.as_ref().is_none_or(|b| hits > b.0) {
            best = Some((hits, seg));
        }
    }
    Ok(best.map(|(_, seg)| seg))
}

/// 为搜索命中的视频直接解析最匹配的秒级跳转片段（优先级：语音台词 > 关键帧最高命中 OCR/物体 > SigLIP2 视觉语义）。
pub fn resolve_video_matched_segment(
    conn: &Connection, asset_id: &str, query: &str, query_vec: Option<&[f32]>,
) -> Option<Value> {
    if let Ok(Some(seg)) = best_matching_transcript_segment(conn, asset_id, query) {
        return Some(json!({ "start_ms": seg.start_ms, "end_ms": seg.end_ms, "source": "asr_transcript", "snippet": seg.text }));
    }
    let terms = query_match_terms(query);
    if !terms.is_empty() {
        if let Ok(mut stmt) = conn.prepare("SELECT start_ms, end_ms, ocr_text, objects_json FROM analysis_video_segments WHERE asset_id = ?1 ORDER BY segment_idx ASC") {
            if let Ok(mut rows) = stmt.query([asset_id]) {
                let mut best: Option<(usize, u64, u64, String)> = None;
                while let Ok(Some(row)) = rows.next() {
                    let (s, e): (i64, i64) = (row.get(0).unwrap_or(0), row.get(1).unwrap_or(0));
                    let (ocr, objs): (String, String) = (row.get(2).unwrap_or_default(), row.get(3).unwrap_or_default());
                    let hay = strip_punct_lower(&format!("{ocr} {objs}"));
                    let hits = terms.iter().filter(|t| hay.contains(t.as_str())).count();
                    if hits > 0 && best.as_ref().is_none_or(|b| hits > b.0) {
                        let snippet = if !ocr.is_empty() { ocr } else { objs };
                        best = Some((hits, s.max(0) as u64, e.max(0) as u64, snippet));
                    }
                }
                if let Some((_, start_ms, end_ms, snippet)) = best {
                    return Some(json!({ "start_ms": start_ms, "end_ms": end_ms, "source": "video_ocr_object", "snippet": snippet }));
                }
            }
        }
    }
    #[cfg(target_os = "macos")]
    if let Some(qvec) = query_vec {
        if let Ok(Some((s, e, score))) = crate::video_analysis::best_matching_segment(conn, asset_id, qvec) {
            return Some(json!({ "start_ms": s, "end_ms": e, "source": "video_semantic", "score": (score * 1000.0).round() / 1000.0 }));
        }
    }
    #[cfg(not(target_os = "macos"))]
    let _ = query_vec;
    None
}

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
}
