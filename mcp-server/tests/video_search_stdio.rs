use potags_core::Engine;
use rusqlite::Connection;
use serde_json::{json, Value};
use std::io::Write;
use std::process::{Command, Stdio};
use tempfile::tempdir;

#[test]
fn video_search_over_stdio_exposes_only_timing_and_source() {
    let dir = tempdir().unwrap();
    let db = dir.path().join("test.sqlite");
    drop(Engine::open(&db).unwrap());
    let conn = Connection::open(&db).unwrap();
    conn.execute_batch(
        "INSERT INTO libraries(library_id, name, is_primary, created_at, updated_at)
         VALUES ('main', 'Main', 1, 'now', 'now'), ('other', 'Other', 0, 'now', 'now');
         INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename,
                                    imported_at, updated_at, is_deleted, vault_state)
         VALUES ('clip', 'main', 'video', 'river.mov', 'now', 'now', 0, 'none'),
                ('private', 'main', 'video', 'river.mov', 'now', 'now', 0, 'encrypted_vault'),
                ('deleted', 'main', 'video', 'river.mov', 'now', 'now', 1, 'none'),
                ('external', 'other', 'video', 'river.mov', 'now', 'now', 0, 'none');
         INSERT INTO analysis_video_transcripts
             (asset_id, segment_idx, library_id, start_ms, end_ms, text, updated_at)
         SELECT asset_id, 0, origin_library_id, 1000, 2100, 'river ASR-local-only', 'now'
             FROM logical_assets;
         INSERT INTO analysis_video_segments
             (asset_id, segment_idx, library_id, start_ms, end_ms, keyframe_ms,
              sharpness_score, ocr_text, updated_at)
         VALUES ('clip', 0, 'main', 4000, 6000, 5100, 60, 'river OCR-local-only', 'now');",
    )
    .unwrap();
    drop(conn);
    let mut proc = Command::new(env!("CARGO_BIN_EXE_potags-mcp-server"))
        .env("POTAGS_DB", &db)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let request = json!({
        "jsonrpc":"2.0", "id":23, "method":"tools/call",
        "params": { "name":"potags_search_photos", "arguments": { "query":"river" } }
    });
    writeln!(proc.stdin.take().unwrap(), "{request}").unwrap();
    let output = proc.wait_with_output().unwrap();
    assert!(output.status.success());
    let response: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert_eq!(response["id"], 23);
    let text = response["result"]["content"][0]["text"].as_str().unwrap();
    assert!(!text.contains("local-only"));
    let items: Vec<Value> = serde_json::from_str(text).unwrap();
    assert_eq!(items.len(), 1);
    let item = &items[0];
    assert_eq!(item["asset_id"], "clip");
    assert_eq!(
        item["matched_segment"],
        json!({
            "source":"asr_transcript", "start_ms":1000, "end_ms":2100
        })
    );
    assert_eq!(
        item["matched_segments"],
        json!([
            { "source":"asr_transcript", "start_ms":1000, "end_ms":2100, "seek_ms":1000 },
            { "source":"video_ocr_object", "start_ms":4000, "end_ms":6000, "seek_ms":5100 }
        ])
    );
}
