use potags_core::Engine;
use rusqlite::Connection;
use serde_json::{json, Value};
use std::io::Write;
use std::process::{Command, Stdio};
use tempfile::tempdir;

fn assert_no_host_paths(val: &Value, forbidden: &[&str]) {
    match val {
        Value::String(s) => {
            for needle in forbidden {
                assert!(
                    !s.contains(needle),
                    "leaked forbidden path fragment '{needle}' inside string '{s}'"
                );
            }
        }
        Value::Array(arr) => {
            for item in arr {
                assert_no_host_paths(item, forbidden);
            }
        }
        Value::Object(obj) => {
            for key in [
                "primary_abs_path",
                "root_abs_path",
                "abs_path",
                "path",
                "thumb_rel_path",
                "preview_path",
            ] {
                assert!(
                    obj.get(key).is_none(),
                    "forbidden path key '{key}' present in object: {obj:?}"
                );
            }
            for child in obj.values() {
                assert_no_host_paths(child, forbidden);
            }
        }
        _ => {}
    }
}

#[test]
fn video_search_over_stdio_exposes_only_timing_and_source() {
    let dir = tempdir().unwrap();
    let db = dir.path().join("test.sqlite");
    drop(Engine::open(&db).unwrap());
    let conn = Connection::open(&db).unwrap();
    let watch_root_abs = "/Volumes/ExternalVault/SecretUser/Movies";
    conn.execute_batch(
        &format!(
            "INSERT INTO libraries(library_id, name, is_primary, created_at, updated_at)
             VALUES ('main', 'Main', 1, 'now', 'now'), ('other', 'Other', 0, 'now', 'now');
             INSERT INTO watch_roots(root_id, library_id, display_name, abs_path, is_online, auto_ingest_new, created_at)
             VALUES ('root-main', 'main', 'Movies', '{watch_root_abs}', 1, 1, 'now');
             INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename,
                                        imported_at, updated_at, is_deleted, vault_state)
             VALUES ('clip', 'main', 'video', 'river.mov', 'now', 'now', 0, 'none'),
                    ('clip-sensitive', 'main', 'video', 'river_id.mov', 'now', 'now', 0, 'none'),
                    ('private', 'main', 'video', 'river.mov', 'now', 'now', 0, 'encrypted_vault'),
                    ('deleted', 'main', 'video', 'river.mov', 'now', 'now', 1, 'none'),
                    ('external', 'other', 'video', 'river.mov', 'now', 'now', 0, 'none');
             INSERT INTO file_instances(file_id, asset_id, watch_root_id, rel_path, role, mime_type,
                                        byte_size, mtime_ns, quick_hash, hash_state, created_at)
             VALUES ('file-clip', 'clip', 'root-main', '2026/river.mov', 'primary', 'video/quicktime', 1000, 1, 'qh', 'verified', 'now'),
                    ('file-clip-sens', 'clip-sensitive', 'root-main', '2026/river_id.mov', 'primary', 'video/quicktime', 1000, 1, 'qh', 'verified', 'now');
             INSERT INTO analysis_video_transcripts
                 (asset_id, segment_idx, library_id, start_ms, end_ms, text, updated_at)
             SELECT asset_id, 0, origin_library_id, 1000, 2100, 'river ASR-local-only', 'now'
                 FROM logical_assets;
             INSERT INTO analysis_video_segments
                 (asset_id, segment_idx, library_id, start_ms, end_ms, keyframe_ms,
                  sharpness_score, ocr_text, updated_at)
             VALUES ('clip', 0, 'main', 4000, 6000, 5100, 60, 'river OCR-local-only', 'now');
             INSERT INTO asset_signals(signal_id, asset_id, signal_type, extractor_name, extractor_version,
                                       confidence, text_summary, payload_json, created_at, updated_at)
             VALUES ('sig-priv', 'clip-sensitive', 'exif_extended', 'potags_privacy_guard', '3',
                     0.9, '身份证', '{{\"suggest_vault\":true,\"has_sensitive_id\":true,\"nsfw_level\":\"safe\"}}', 'now', 'now');"
        ),
    )
    .unwrap();
    drop(conn);

    let mut proc = Command::new(env!("CARGO_BIN_EXE_potags-mcp-server"))
        .env("POTAGS_DB", &db)
        .env_remove("POTAGS_SOCKET")
        .env_remove("POTAGS_MCP_USE_DAEMON")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let req1 = json!({
        "jsonrpc":"2.0", "id":23, "method":"tools/call",
        "params": { "name":"potags_search_photos", "arguments": { "query":"river" } }
    });
    let req2 = json!({
        "jsonrpc":"2.0", "id":24, "method":"tools/call",
        "params": { "name":"potags_get_asset_signals", "arguments": { "asset_id":"clip" } }
    });
    let req3 = json!({
        "jsonrpc":"2.0", "id":25, "method":"tools/call",
        "params": { "name":"potags_search_photos", "arguments": { "query":"river", "safety_filter_mode":"off" } }
    });
    let req4 = json!({
        "jsonrpc":"2.0", "id":26, "method":"tools/call",
        "params": { "name":"potags_get_asset_signals", "arguments": { "asset_id":"clip-sensitive", "safety_filter_mode":"strict" } }
    });
    {
        let mut stdin = proc.stdin.take().unwrap();
        writeln!(stdin, "{req1}").unwrap();
        writeln!(stdin, "{req2}").unwrap();
        writeln!(stdin, "{req3}").unwrap();
        writeln!(stdin, "{req4}").unwrap();
    }
    let output = proc.wait_with_output().unwrap();
    assert!(output.status.success());
    let stdout_str = String::from_utf8(output.stdout).unwrap();
    let lines: Vec<Value> = stdout_str
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(lines.len(), 4);

    // 1. Search (default strict) blocks clip-sensitive, strips primary_abs_path & all host paths
    let response = &lines[0];
    assert_eq!(response["id"], 23);
    let text = response["result"]["content"][0]["text"].as_str().unwrap();
    assert!(!text.contains("local-only"));
    let items: Vec<Value> = serde_json::from_str(text).unwrap();
    assert_eq!(items.len(), 1);
    let item = &items[0];
    assert_eq!(item["asset_id"], "clip");
    assert!(item.get("primary_abs_path").is_none());
    assert_no_host_paths(&Value::Array(items.clone()), &["/Users/", "/Volumes/", watch_root_abs]);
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

    // 2. Detail (potags_get_asset_signals) strips primary_abs_path & all host paths
    let detail_text = lines[1]["result"]["content"][0]["text"].as_str().unwrap();
    let detail: Value = serde_json::from_str(detail_text).unwrap();
    assert!(detail.get("primary_abs_path").is_none());
    assert!(detail["asset"].get("primary_abs_path").is_none());
    assert_eq!(detail["files"][0]["rel_path"], "asset://file-clip");
    assert_no_host_paths(&detail, &["/Users/", "/Volumes/", watch_root_abs]);

    // 3. safety_filter_mode=off allows non-vault clip-sensitive, still hides encrypted_vault
    let off_text = lines[2]["result"]["content"][0]["text"].as_str().unwrap();
    let off_items: Vec<Value> = serde_json::from_str(off_text).unwrap();
    assert_eq!(off_items.len(), 2);
    assert_no_host_paths(&Value::Array(off_items), &["/Users/", "/Volumes/", watch_root_abs]);

    // 4. safety_filter_mode=strict blocks potags_get_asset_signals on clip-sensitive
    assert_eq!(lines[3]["error"]["code"], -32003);
    assert_eq!(lines[3]["error"]["message"], "ASSET_NOT_FOUND");
}

#[test]
fn missing_db_over_stdio_fails_with_clear_error() {
    let dir = tempdir().unwrap();
    let missing_db = dir.path().join("nonexistent.sqlite");
    let output = Command::new(env!("CARGO_BIN_EXE_potags-mcp-server"))
        .env("POTAGS_DB", &missing_db)
        .env_remove("POTAGS_SOCKET")
        .env_remove("POTAGS_MCP_USE_DAEMON")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .output()
        .unwrap();
    assert!(!output.status.success());
    let stderr = String::from_utf8_lossy(&output.stderr);
    assert!(
        stderr.contains("POTags database not found"),
        "unexpected stderr: {stderr}"
    );
}
