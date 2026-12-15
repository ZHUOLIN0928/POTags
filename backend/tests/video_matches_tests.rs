use potags_core::{rpc::dispatch_line, speech_asr::resolve_video_matched_segment, Engine};
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use tempfile::{tempdir, TempDir};

fn test_library() -> (TempDir, Engine, Connection) {
    let dir = tempdir().unwrap();
    let path = dir.path().join("video.sqlite");
    let engine = Engine::open(&path).unwrap();
    let conn = Connection::open(path).unwrap();
    conn.execute_batch(
        "INSERT INTO libraries(library_id, name, is_primary, created_at, updated_at)
         VALUES ('main', 'Main', 1, 'now', 'now'), ('other', 'Other', 0, 'now', 'now');
         INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename,
                                    imported_at, updated_at, is_deleted, vault_state)
         VALUES ('clip', 'main', 'video', 'bridge sunset.mov', 'now', 'now', 0, 'none'),
                ('vault', 'main', 'video', 'bridge sunset.mov', 'now', 'now', 0, 'encrypted_vault'),
                ('trash', 'main', 'video', 'bridge sunset.mov', 'now', 'now', 1, 'none'),
                ('unrelated', 'other', 'video', 'bridge sunset.mov', 'now', 'now', 0, 'none'),
                ('still', 'main', 'photo', 'bridge sunset.jpg', 'now', 'now', 0, 'none');",
    )
    .unwrap();
    (dir, engine, conn)
}

fn search(engine: &Engine, phase: &str) -> Value {
    let wire = json!({
        "jsonrpc": "2.0", "id": 23, "method": "search.query",
        "params": {
            "library_id": "main", "query": "bridge sunset", "phase": phase,
            "filters": { "media_kind": "video" }, "limit": 12
        }
    });
    let result = dispatch_line(engine, &wire.to_string()).result.unwrap();
    assert_eq!(result["search_stage"], phase);
    assert_eq!(result["total_matched"], 1);
    assert_eq!(result["items"].as_array().unwrap().len(), 1);
    assert_eq!(result["items"][0]["asset_id"], "clip");
    result["items"][0].clone()
}

#[test]
fn multiple_jumps_preserve_primary_and_resolve_representative_keyframe() {
    let (_dir, engine, conn) = test_library();
    let before = search(&engine, "fast");
    assert!(before.get("matched_segments").is_none());
    conn.execute_batch(
        "INSERT INTO analysis_video_transcripts
             (asset_id, segment_idx, library_id, start_ms, end_ms, text, updated_at)
         VALUES ('clip', 0, 'main', 500, 1600, 'Bridge', 'now'),
                ('clip', 1, 'main', 4100, 6600, 'Bridge at sunset!', 'now'),
                ('clip', 2, 'main', 4100, 7000, 'duplicate bridge sunset', 'now'),
                ('clip', 3, 'other', 7000, 8000, 'foreign bridge sunset', 'now'),
                ('clip', 4, 'main', 8200, 8100, 'invalid bridge sunset', 'now');
         INSERT INTO analysis_video_segments
             (asset_id, segment_idx, library_id, start_ms, end_ms, keyframe_ms,
              sharpness_score, ocr_text, objects_json, updated_at)
         VALUES ('clip', 0, 'main', 0, 4000, 500, 90, 'bridge', '[]', 'now'),
                ('clip', 1, 'main', 9000, 21000, 18750, 90, 'bridge sunset', '[]', 'now'),
                ('clip', 2, 'main', 21500, 22000, 35000, 90, '', '[\"bridge\"]', 'now'),
                ('clip', 3, 'other', 22000, 23000, 22500, 90, 'bridge sunset', '[]', 'now');",
    )
    .unwrap();
    for phase in ["fast", "deep", "all"] {
        let clip = search(&engine, phase);
        assert_eq!(
            clip["matched_segment"],
            json!({
                "source": "asr_transcript", "start_ms": 4100, "end_ms": 6600, "snippet": "Bridge at sunset!"
            })
        );
        assert_eq!(
            clip["matched_segments"],
            json!([
                { "source": "asr_transcript", "start_ms": 4100, "end_ms": 6600, "seek_ms": 4100 },
                { "source": "asr_transcript", "start_ms": 500, "end_ms": 1600, "seek_ms": 500 },
                { "source": "video_ocr_object", "start_ms": 9000, "end_ms": 21000, "seek_ms": 18750 },
                { "source": "video_ocr_object", "start_ms": 21500, "end_ms": 22000, "seek_ms": 21500 }
            ])
        );
        if phase == "fast" {
            assert_eq!(clip["match_meta"], before["match_meta"]);
        }
    }
}

#[test]
fn ranking_is_bounded_and_a_better_late_phrase_displaces_a_tie() {
    let (_dir, engine, mut conn) = test_library();
    let tx = conn.transaction().unwrap();
    for idx in 0..1000 {
        tx.execute(
            "INSERT INTO analysis_video_transcripts
             (asset_id, segment_idx, library_id, start_ms, end_ms, text, updated_at)
             VALUES ('clip', ?1, 'main', ?1*1000, ?1*1000+500, ?2, 'now')",
            params![
                idx,
                if idx == 999 {
                    "bridge sunset"
                } else {
                    "bridge"
                }
            ],
        )
        .unwrap();
    }
    tx.commit().unwrap();
    let clip = search(&engine, "all");
    let jumps = clip["matched_segments"].as_array().unwrap();
    let times: Vec<u64> = jumps
        .iter()
        .map(|j| j["seek_ms"].as_u64().unwrap())
        .collect();
    assert_eq!(times, [999000, 0, 1000, 2000, 3000]);
    assert_eq!(clip["matched_segment"]["start_ms"], 999000);
}

#[test]
fn existing_chinese_transcript_matching_ignores_spaces_and_nonpublic_assets() {
    let (_dir, _engine, conn) = test_library();
    conn.execute_batch(
        "INSERT INTO analysis_video_transcripts
             (asset_id, segment_idx, library_id, start_ms, end_ms, text, updated_at)
         SELECT asset_id, 0, origin_library_id, 6400, 7900, '跨 江，大 桥', 'now' FROM logical_assets;"
    ).unwrap();
    let resolve = |id| resolve_video_matched_segment(&conn, id, "跨江大桥", None);
    assert_eq!(resolve("clip").unwrap()["start_ms"], 6400);
    assert!(resolve("vault").is_none());
    assert!(resolve("trash").is_none());
    assert!(resolve("still").is_none());
}
