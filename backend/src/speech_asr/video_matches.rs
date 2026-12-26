//! Bounded per-video search jumps. The first hit retains the original local snippet;
//! all alternatives are timeline metadata only, never a second copy of the transcript.
use super::TranscriptSegment;
use anyhow::Result;
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::collections::HashMap;

const MAX_JUMPS: usize = 5;
const ASR: &str = "asr_transcript";
const VISUAL: &str = "video_ocr_object";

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
        let cjk: Vec<char> = t
            .chars()
            .filter(|c| ('\u{4E00}'..='\u{9FFF}').contains(c))
            .collect();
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

struct Hit {
    source: &'static str,
    hits: usize,
    seek_ms: u64,
    segment: TranscriptSegment,
}

impl Hit {
    fn rank(&self) -> (bool, usize) {
        (self.source == ASR, self.hits)
    }

    fn jump(&self) -> Value {
        json!({
            "source": self.source, "start_ms": self.segment.start_ms,
            "end_ms": self.segment.end_ms, "seek_ms": self.seek_ms
        })
    }
}

// Stable ties keep the first segment_idx, as the old single-hit resolver did.
// Never collect or sort a long recording's entire transcript in memory.
fn retain_hit(best: &mut Vec<Hit>, hit: Hit) {
    if let Some(i) = best.iter().position(|h| h.seek_ms == hit.seek_ms) {
        if best[i].rank() >= hit.rank() {
            return;
        }
        best.remove(i);
    }
    let pos = best.partition_point(|h| h.rank() >= hit.rank());
    if pos < MAX_JUMPS {
        best.insert(pos, hit);
        best.truncate(MAX_JUMPS);
    }
}

fn transcript_matches(conn: &Connection, asset_id: &str, terms: &[String]) -> Result<Vec<Hit>> {
    let mut best = Vec::new();
    if terms.is_empty() {
        return Ok(best);
    }
    let mut stmt = conn.prepare_cached(
        "SELECT t.start_ms, t.end_ms, t.text, t.confidence
         FROM analysis_video_transcripts t
         JOIN logical_assets a ON a.asset_id = t.asset_id AND a.origin_library_id = t.library_id
         WHERE t.asset_id = ?1 AND a.is_deleted = 0 AND a.vault_state = 'none'
           AND a.media_kind = 'video' AND t.start_ms >= 0 AND t.end_ms >= t.start_ms
         ORDER BY t.segment_idx ASC",
    )?;
    let mut rows = stmt.query([asset_id])?;
    while let Some(row) = rows.next()? {
        let text: String = row.get(2)?;
        let norm = strip_punct_lower(&text);
        let compact: String = norm.chars().filter(|c| !c.is_whitespace()).collect();
        let hits = terms
            .iter()
            .filter(|t| norm.contains(t.as_str()) || compact.contains(t.as_str()))
            .count();
        if hits == 0 {
            continue;
        }
        let start_ms = row.get(0)?;
        retain_hit(
            &mut best,
            Hit {
                source: ASR,
                hits,
                seek_ms: start_ms,
                segment: TranscriptSegment {
                    start_ms,
                    end_ms: row.get(1)?,
                    text,
                    confidence: row.get::<_, f64>(3)? as f32,
                },
            },
        );
    }
    Ok(best)
}

pub fn best_matching_transcript_segment(
    conn: &Connection,
    asset_id: &str,
    query: &str,
) -> Result<Option<TranscriptSegment>> {
    Ok(
        transcript_matches(conn, asset_id, &query_match_terms(query))?
            .into_iter()
            .next()
            .map(|hit| hit.segment),
    )
}

fn add_visual_matches(
    conn: &Connection,
    asset_id: &str,
    terms: &[String],
    best: &mut Vec<Hit>,
) -> Result<()> {
    let mut stmt = conn.prepare_cached(
        "SELECT s.start_ms, s.end_ms, s.keyframe_ms, s.ocr_text, s.objects_json
         FROM analysis_video_segments s
         JOIN logical_assets a ON a.asset_id = s.asset_id AND a.origin_library_id = s.library_id
         WHERE s.asset_id = ?1 AND a.is_deleted = 0 AND a.vault_state = 'none'
           AND a.media_kind = 'video' AND s.start_ms >= 0 AND s.end_ms >= s.start_ms
         ORDER BY s.segment_idx ASC",
    )?;
    let mut rows = stmt.query([asset_id])?;
    while let Some(row) = rows.next()? {
        let ocr: String = row.get(3)?;
        let objects: String = row.get(4)?;
        let hay = strip_punct_lower(&format!("{ocr} {objects}"));
        let hits = terms.iter().filter(|t| hay.contains(t.as_str())).count();
        if hits == 0 {
            continue;
        }
        let start_ms = row.get(0)?;
        let end_ms = row.get(1)?;
        let seek_ms = row
            .get::<_, u64>(2)
            .ok()
            .filter(|ms| (start_ms..end_ms).contains(ms))
            .unwrap_or(start_ms);
        retain_hit(
            best,
            Hit {
                source: VISUAL,
                hits,
                seek_ms,
                segment: TranscriptSegment {
                    start_ms,
                    end_ms,
                    text: if ocr.is_empty() { objects } else { ocr },
                    confidence: 0.0,
                },
            },
        );
    }
    Ok(())
}

pub(crate) struct VideoMatches {
    pub primary: Value,
    #[allow(dead_code)]
    pub jumps: Vec<Value>,
}

pub(crate) fn resolve_video_matches(
    conn: &Connection,
    asset_id: &str,
    query: &str,
    query_vec: Option<&[f32]>,
) -> Option<VideoMatches> {
    let terms = query_match_terms(query);
    let mut best = transcript_matches(conn, asset_id, &terms).unwrap_or_default();
    if !terms.is_empty() && best.len() < MAX_JUMPS {
        // Missing analysis tables in older read-only libraries are not a search failure.
        let _ = add_visual_matches(conn, asset_id, &terms, &mut best);
    }
    if let Some(first) = best.first() {
        let primary = json!({
            "start_ms": first.segment.start_ms, "end_ms": first.segment.end_ms,
            "source": first.source, "snippet": first.segment.text
        });
        return Some(VideoMatches {
            primary,
            jumps: best.iter().map(Hit::jump).collect(),
        });
    }
    #[cfg(target_os = "macos")]
    if let Some(qvec) = query_vec {
        if let Ok(Some((s, e, score))) =
            crate::video_analysis::best_matching_segment(conn, asset_id, qvec)
        {
            if e >= s && score.is_finite() {
                return Some(VideoMatches {
                    primary: json!({ "start_ms": s, "end_ms": e, "source": "video_semantic", "score": (score * 1000.0).round() / 1000.0 }),
                    jumps: vec![
                        json!({ "start_ms": s, "end_ms": e, "seek_ms": s, "source": "video_semantic" }),
                    ],
                });
            }
        }
    }
    #[cfg(not(target_os = "macos"))]
    let _ = query_vec;
    None
}

/// Batch-load transcript + visual segment matches for all videos in a search result page
/// using exactly 2 `json_each(?1)` queries instead of per-video N+1 queries.
#[allow(dead_code)]
pub(crate) fn resolve_video_matches_batch(
    conn: &Connection,
    library_id: &str,
    video_ids: &[String],
    query: &str,
) -> Result<HashMap<String, VideoMatches>> {
    let mut out = HashMap::new();
    let terms = query_match_terms(query);
    if video_ids.is_empty() || terms.is_empty() {
        return Ok(out);
    }
    let ids_json = serde_json::to_string(video_ids)?;
    let mut hits_by_id: HashMap<String, Vec<Hit>> = HashMap::new();

    if let Ok(mut stmt) = conn.prepare_cached(
        "SELECT t.asset_id, t.start_ms, t.end_ms, t.text, t.confidence
         FROM analysis_video_transcripts t
         JOIN logical_assets a ON a.asset_id = t.asset_id AND a.origin_library_id = t.library_id
         WHERE t.library_id = ?2 AND t.asset_id IN (SELECT value FROM json_each(?1))
           AND a.is_deleted = 0 AND a.vault_state = 'none'
           AND a.media_kind = 'video' AND t.start_ms >= 0 AND t.end_ms >= t.start_ms
         ORDER BY t.asset_id ASC, t.segment_idx ASC",
    ) {
        if let Ok(mut rows) = stmt.query(params![ids_json, library_id]) {
            while let Ok(Some(row)) = rows.next() {
                let (Ok(aid), Ok(start_ms), Ok(end_ms), Ok(text), Ok(conf)) = (
                    row.get::<_, String>(0),
                    row.get::<_, u64>(1),
                    row.get::<_, u64>(2),
                    row.get::<_, String>(3),
                    row.get::<_, f64>(4),
                ) else {
                    continue;
                };
                let norm = strip_punct_lower(&text);
                let compact: String = norm.chars().filter(|c| !c.is_whitespace()).collect();
                let hits = terms
                    .iter()
                    .filter(|t| norm.contains(t.as_str()) || compact.contains(t.as_str()))
                    .count();
                if hits == 0 {
                    continue;
                }
                retain_hit(
                    hits_by_id.entry(aid).or_default(),
                    Hit {
                        source: ASR,
                        hits,
                        seek_ms: start_ms,
                        segment: TranscriptSegment {
                            start_ms,
                            end_ms,
                            text,
                            confidence: conf as f32,
                        },
                    },
                );
            }
        }
    }

    if let Ok(mut stmt) = conn.prepare_cached(
        "SELECT s.asset_id, s.start_ms, s.end_ms, s.keyframe_ms, s.ocr_text, s.objects_json
         FROM analysis_video_segments s
         JOIN logical_assets a ON a.asset_id = s.asset_id AND a.origin_library_id = s.library_id
         WHERE s.library_id = ?2 AND s.asset_id IN (SELECT value FROM json_each(?1))
           AND a.is_deleted = 0 AND a.vault_state = 'none'
           AND a.media_kind = 'video' AND s.start_ms >= 0 AND s.end_ms >= s.start_ms
         ORDER BY s.asset_id ASC, s.segment_idx ASC",
    ) {
        if let Ok(mut rows) = stmt.query(params![ids_json, library_id]) {
            while let Ok(Some(row)) = rows.next() {
                let (Ok(aid), Ok(start_ms), Ok(end_ms), Ok(ocr), Ok(objects)) = (
                    row.get::<_, String>(0),
                    row.get::<_, u64>(1),
                    row.get::<_, u64>(2),
                    row.get::<_, String>(4),
                    row.get::<_, String>(5),
                ) else {
                    continue;
                };
                if hits_by_id.get(&aid).is_some_and(|v| v.len() >= MAX_JUMPS) {
                    continue;
                }
                let hay = strip_punct_lower(&format!("{ocr} {objects}"));
                let hits = terms.iter().filter(|t| hay.contains(t.as_str())).count();
                if hits == 0 {
                    continue;
                }
                let seek_ms = row
                    .get::<_, u64>(3)
                    .ok()
                    .filter(|ms| (start_ms..end_ms).contains(ms))
                    .unwrap_or(start_ms);
                retain_hit(
                    hits_by_id.entry(aid).or_default(),
                    Hit {
                        source: VISUAL,
                        hits,
                        seek_ms,
                        segment: TranscriptSegment {
                            start_ms,
                            end_ms,
                            text: if ocr.is_empty() { objects } else { ocr },
                            confidence: 0.0,
                        },
                    },
                );
            }
        }
    }

    for (aid, best) in hits_by_id {
        if let Some(first) = best.first() {
            let primary = json!({
                "start_ms": first.segment.start_ms, "end_ms": first.segment.end_ms,
                "source": first.source, "snippet": first.segment.text
            });
            out.insert(
                aid,
                VideoMatches {
                    primary,
                    jumps: best.iter().map(Hit::jump).collect(),
                },
            );
        }
    }
    Ok(out)
}

/// Original single-hit API for consumers that do not need timeline alternatives.
pub fn resolve_video_matched_segment(
    conn: &Connection,
    asset_id: &str,
    query: &str,
    query_vec: Option<&[f32]>,
) -> Option<Value> {
    resolve_video_matches(conn, asset_id, query, query_vec).map(|matches| matches.primary)
}
