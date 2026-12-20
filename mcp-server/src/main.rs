use anyhow::{anyhow, Result};
use potags_core::{
    models::{AlbumsListParams, AssetsDetailParams, SearchFilters, SearchQueryParams},
    Engine,
};
use serde_json::{json, Value};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

// A hit can reference speech or OCR from a local recording. Never forward its
// raw snippet, paths or nested payloads to an external tool consumer.
fn public_video_jump(hit: &Value) -> Option<Value> {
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

fn redact(mut asset: Value) -> Value {
    if let Some(object) = asset.as_object_mut() {
        for key in ["path", "abs_path", "thumb_rel_path"] {
            object.remove(key);
        }
        if let Some(hit) = object.remove("matched_segment").as_ref().and_then(public_video_jump) {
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
                    file_obj.remove("path");
                    file_obj.remove("abs_path");
                    file_obj.remove("root_abs_path");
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
                    if signal_obj.get("extractor_name").and_then(Value::as_str) == Some("user_tags") {
                        signal_obj.remove("text_summary");
                    }
                }
            }
        }
    }
    asset
}

fn tool_definitions() -> Value {
    let contract: Value = serde_json::from_str(include_str!("../../contracts/mcp/tools_v1.json"))
        .expect("contracts/mcp/tools_v1.json must be valid JSON");
    contract["tools"].clone()
}

fn resolve_library_id(engine: &Engine, args: &Value) -> Result<String> {
    if let Some(id) = args
        .get("library_id")
        .and_then(Value::as_str)
        .filter(|value| !value.trim().is_empty())
    {
        return Ok(id.to_string());
    }
    engine.default_library_id()
}

fn opt_str(args: &Value, key: &str) -> Option<String> {
    args.get(key)
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .map(str::to_string)
}

fn text_content<T: serde::Serialize>(value: &T) -> Result<Value> {
    Ok(json!({
        "content": [{
            "type": "text",
            "text": serde_json::to_string(value)?
        }]
    }))
}

fn call_tool(engine: &Engine, params: &Value) -> Result<Value> {
    let name = params
        .get("name")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let args = params.get("arguments").cloned().unwrap_or_else(|| json!({}));

    match name {
        "potags_search_photos" => {
            let query = args
                .get("query")
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow!("INVALID_PARAMS"))?
                .to_string();
            let library_id = resolve_library_id(engine, &args)?;
            let ai_provenance_kind = opt_str(&args, "ai_provenance_kind").filter(|v| v != "any");
            let limit = args.get("limit").and_then(Value::as_i64).unwrap_or(12).clamp(1, 50);

            let result = engine.search(SearchQueryParams {
                library_id,
                query,
                filters: Some(SearchFilters {
                    ai_provenance_kind,
                    media_kind: None,
                    has_ocr: None,
                    date_from: opt_str(&args, "date_from"),
                    date_to: opt_str(&args, "date_to"),
                }),
                limit,
            })?;
            let items: Vec<Value> = result
                .get("items")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default()
                .into_iter()
                .map(redact)
                .collect();
            text_content(&items)
        }
        "potags_get_asset_signals" => {
            let asset_id = opt_str(&args, "asset_id").ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
            let detail = engine.asset_detail(AssetsDetailParams { asset_id })?;
            text_content(&redact(detail))
        }
        "potags_list_albums" => {
            let library_id = resolve_library_id(engine, &args)?;
            let include_smart = args.get("include_smart").and_then(Value::as_bool).unwrap_or(true);
            let mut result = engine.albums(AlbumsListParams { library_id })?;
            if !include_smart {
                if let Some(obj) = result.as_object_mut() {
                    obj.insert("smart_albums".into(), json!([]));
                }
            }
            text_content(&result)
        }
        _ => Err(anyhow!("METHOD_NOT_FOUND")),
    }
}

fn map_error(message: &str) -> (i32, &'static str) {
    match message {
        "INVALID_REQUEST" => (-32600, "INVALID_REQUEST"),
        "METHOD_NOT_FOUND" => (-32601, "METHOD_NOT_FOUND"),
        "INVALID_PARAMS" => (-32602, "INVALID_PARAMS"),
        "LIBRARY_NOT_FOUND" => (-32001, "LIBRARY_NOT_FOUND"),
        "ASSET_NOT_FOUND" => (-32003, "ASSET_NOT_FOUND"),
        "VAULT_LOCKED" => (-32004, "VAULT_LOCKED"),
        _ => (-32603, "internal error"),
    }
}

fn error_response(id: Value, code: i32, message: impl Into<String>) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": { "code": code, "message": message.into() }
    })
}

fn handle(engine: &Engine, request: Value) -> Option<Value> {
    if !request.is_object() {
        return Some(error_response(Value::Null, -32600, "INVALID_REQUEST"));
    }
    let id = request.get("id")?.clone();
    let Some(method) = request.get("method").and_then(Value::as_str) else {
        return Some(error_response(id, -32600, "INVALID_REQUEST"));
    };
    let params = request.get("params").cloned().unwrap_or_else(|| json!({}));

    let outcome: Result<Value> = match method {
        "initialize" => Ok(json!({
            "protocolVersion": "2024-11-05",
            "capabilities": { "tools": {} },
            "serverInfo": { "name": "potags", "version": "0.1.0" }
        })),
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({ "tools": tool_definitions() })),
        "tools/call" => call_tool(engine, &params),
        _ => Err(anyhow!("METHOD_NOT_FOUND")),
    };

    Some(match outcome {
        Ok(result) => json!({ "jsonrpc": "2.0", "id": id, "result": result }),
        Err(error) => {
            let raw = error.to_string();
            let (code, message) = map_error(&raw);
            error_response(id, code, message)
        }
    })
}

fn handle_line(engine: &Engine, line: &str) -> Option<Value> {
    match serde_json::from_str::<Value>(line) {
        Ok(request) => handle(engine, request),
        Err(_) => Some(error_response(Value::Null, -32600, "INVALID_REQUEST")),
    }
}

const MAX_STDIN_LINE_BYTES: usize = 4 * 1024 * 1024;

async fn read_line_capped<R: AsyncBufReadExt + Unpin>(
    reader: &mut R,
    buf: &mut Vec<u8>,
    limit: usize,
) -> std::io::Result<Option<bool>> {
    buf.clear();
    let mut overflow = false;
    let mut saw_any = false;
    loop {
        let available = reader.fill_buf().await?;
        if available.is_empty() {
            return Ok(saw_any.then_some(!overflow));
        }
        saw_any = true;
        if let Some(pos) = available.iter().position(|&b| b == b'\n') {
            if !overflow {
                if buf.len() + pos > limit {
                    overflow = true;
                } else {
                    buf.extend_from_slice(&available[..pos]);
                }
            }
            reader.consume(pos + 1);
            return Ok(Some(!overflow));
        }
        let chunk_len = available.len();
        if !overflow {
            if buf.len() + chunk_len > limit {
                overflow = true;
                buf.clear();
            } else {
                buf.extend_from_slice(available);
            }
        }
        reader.consume(chunk_len);
    }
}

#[tokio::main]
async fn main() -> Result<()> {
    let path = std::env::var("POTAGS_DB").unwrap_or_else(|_| {
        std::env::var("HOME")
            .map(|h| format!("{h}/Library/Application Support/POTags/Library/potags.sqlite"))
            .unwrap_or_else(|_| "./.dev/libraries/main/potags.sqlite".into())
    });
    let engine = Engine::open_for_mcp(path)?;
    // 后台闲时自动释放 SigLIP2 文本会话与向量缓存，避免 MCP 长驻进程永久占用大块内存
    std::thread::spawn(|| loop {
        std::thread::sleep(std::time::Duration::from_secs(60));
        potags_core::model_lifecycle::unload_idle_models(std::time::Duration::from_secs(120));
    });
    let mut reader = BufReader::new(tokio::io::stdin());
    let mut out = tokio::io::BufWriter::new(tokio::io::stdout());
    let mut raw = Vec::new();

    while let Some(within_limit) = read_line_capped(&mut reader, &mut raw, MAX_STDIN_LINE_BYTES).await? {
        let response = if !within_limit {
            Some(error_response(Value::Null, -32600, "INVALID_REQUEST"))
        } else {
            let line = match String::from_utf8(std::mem::take(&mut raw)) {
                Ok(s) => s,
                Err(_) => {
                    out.write_all(serde_json::to_string(&error_response(Value::Null, -32600, "INVALID_REQUEST"))?.as_bytes())
                        .await?;
                    out.write_all(b"\n").await?;
                    out.flush().await?;
                    continue;
                }
            };
            if line.trim().is_empty() {
                raw = line.into_bytes();
                continue;
            }
            let eng = engine.clone();
            tokio::task::spawn_blocking(move || handle_line(&eng, &line)).await?
        };
        if let Some(response) = response {
            out.write_all(serde_json::to_string(&response)?.as_bytes())
                .await?;
            out.write_all(b"\n").await?;
            out.flush().await?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use rusqlite::{params, Connection};
    use tempfile::tempdir;

    fn seed_mcp_fixture() -> (tempfile::TempDir, Engine) {
        let dir = tempdir().unwrap();
        let db_path = dir.path().join("mcp.sqlite");
        let _init = Engine::open(&db_path).unwrap();

        let conn = Connection::open(&db_path).unwrap();
        let now = "2026-06-01T00:00:00Z";
        conn.execute(
            "INSERT INTO libraries(library_id, name, is_primary, merge_state, created_at, updated_at)
             VALUES('lib-custom-primary', 'Main', 1, 'active', ?1, ?1)",
            [now],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO watch_roots(root_id, library_id, display_name, abs_path, is_online, auto_ingest_new, created_at)
             VALUES('root-1', 'lib-custom-primary', 'External', '/Users/secret/Photos', 1, 1, ?1)",
            [now],
        )
        .unwrap();

        let assets = [
            (
                "asset-cam-jan",
                "photo",
                "beach_sunrise.jpg",
                "2026-01-15T08:00:00Z",
                "camera_original",
                "none",
                Some("thumbs/cam.jpg"),
            ),
            (
                "asset-ai-mar",
                "photo",
                "beach_render.png",
                "2026-03-20T14:30:00Z",
                "ai_generated",
                "none",
                Some("thumbs/ai.jpg"),
            ),
            (
                "asset-vault-mar",
                "photo",
                "beach_private.jpg",
                "2026-03-21T09:00:00Z",
                "ai_generated",
                "encrypted_vault",
                Some("thumbs/vault.jpg"),
            ),
        ];

        for (id, kind, name, captured, prov, vault, thumb) in assets {
            conn.execute(
                "INSERT INTO logical_assets(
                    asset_id, origin_library_id, media_kind, primary_filename,
                    captured_at, imported_at, thumb_rel_path, ai_provenance_kind,
                    vault_state, is_deleted, updated_at
                 ) VALUES(?1, 'lib-custom-primary', ?2, ?3, ?4, ?5, ?6, ?7, ?8, 0, ?5)",
                params![id, kind, name, captured, now, thumb, prov, vault],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO file_instances(
                    file_id, asset_id, watch_root_id, rel_path, role, mime_type,
                    byte_size, mtime_ns, quick_hash, hash_state, created_at
                 ) VALUES(?1, ?2, 'root-1', ?3, 'primary', 'image/jpeg', 1234, 1, 'qh', 'verified', ?4)",
                params![format!("file-{id}"), id, format!("2026/{name}"), now],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO fts_asset_search(
                    asset_id, primary_filename, location_label, ocr_text, ai_provenance_text, tags_text
                 ) VALUES(?1, ?2, '', '', '', '')",
                params![id, name],
            )
            .unwrap();
        }

        conn.execute(
            "INSERT INTO asset_signals(
                signal_id, asset_id, signal_type, extractor_name, extractor_version,
                confidence, text_summary, payload_json, created_at, updated_at
             ) VALUES
             ('sig-ocr', 'asset-cam-jan', 'ocr_text', 'apple_vision', '1', 0.95, 'Beach Sign', '{\"abs_path\":\"/Users/secret/x\"}', ?1, ?1),
             ('sig-internal', 'asset-cam-jan', 'ai_provenance', 'potags-analysis-v2', '2', 1.0, 'internal', '{\"errors\":[]}', ?1, ?1),
             ('sig-face', 'asset-cam-jan', 'face_summary', 'yunet_sface', '1', 0.9, '1 face', '{\"faces\":[]}', ?1, ?1)",
            [now],
        )
        .unwrap();

        conn.execute(
            "INSERT INTO albums(album_id, origin_library_id, title, album_kind, cover_asset_id, sort_order, created_at, updated_at)
             VALUES
             ('alb-public', 'lib-custom-primary', 'Trips', 'user_manual', 'asset-cam-jan', 1, ?1, ?1),
             ('alb-vault-only', 'lib-custom-primary', 'Secret Only', 'user_manual', NULL, 2, ?1, ?1),
             ('alb-vault-cover', 'lib-custom-primary', 'Secret Cover', 'user_manual', 'asset-vault-mar', 3, ?1, ?1)",
            [now],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO album_assets(album_id, asset_id, origin_library_id, added_at, sort_order)
             VALUES
             ('alb-public', 'asset-cam-jan', 'lib-custom-primary', ?1, 0),
             ('alb-public', 'asset-vault-mar', 'lib-custom-primary', ?1, 1),
             ('alb-vault-only', 'asset-vault-mar', 'lib-custom-primary', ?1, 0),
             ('alb-vault-cover', 'asset-cam-jan', 'lib-custom-primary', ?1, 0)",
            [now],
        )
        .unwrap();

        drop(conn);
        drop(_init);
        let mcp = Engine::open_for_mcp(&db_path).unwrap();
        (dir, mcp)
    }

    #[test]
    fn tools_list_matches_tools_v1_contract() {
        let (_dir, engine) = seed_mcp_fixture();
        let contract: Value =
            serde_json::from_str(include_str!("../../contracts/mcp/tools_v1.json")).unwrap();
        let response = handle(
            &engine,
            json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": {} }),
        )
        .unwrap();
        assert_eq!(response["result"]["tools"], contract["tools"]);
    }

    fn parse_text_content(response: &Value) -> Value {
        let block = &response["result"]["content"][0];
        assert_eq!(block["type"], "text");
        let text = block["text"].as_str().unwrap();
        serde_json::from_str(text).unwrap()
    }

    #[test]
    fn search_photos_filters_provenance_dates_and_excludes_vault() {
        let (_dir, engine) = seed_mcp_fixture();
        let response = handle(
            &engine,
            json!({
                "jsonrpc": "2.0",
                "id": 2,
                "method": "tools/call",
                "params": {
                    "name": "potags_search_photos",
                    "arguments": {
                        "query": "beach",
                        "ai_provenance_kind": "ai_generated",
                        "date_from": "2026-03-01",
                        "date_to": "2026-03-31",
                        "limit": 10
                    }
                }
            }),
        )
        .unwrap();
        let parsed = parse_text_content(&response);
        let items = parsed.as_array().unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["asset_id"], "asset-ai-mar");
        assert!(items[0].get("thumb_rel_path").is_none());
        assert!(items[0].get("abs_path").is_none());

        let any_resp = handle(
            &engine,
            json!({
                "jsonrpc": "2.0",
                "id": 3,
                "method": "tools/call",
                "params": {
                    "name": "potags_search_photos",
                    "arguments": {
                        "query": "beach",
                        "ai_provenance_kind": "any"
                    }
                }
            }),
        )
        .unwrap();
        let any_parsed = parse_text_content(&any_resp);
        let any_items = any_parsed.as_array().unwrap();
        assert_eq!(any_items.len(), 2);

        let missing_query = handle(
            &engine,
            json!({
                "jsonrpc": "2.0",
                "id": 30,
                "method": "tools/call",
                "params": {
                    "name": "potags_search_photos",
                    "arguments": { "limit": 5 }
                }
            }),
        )
        .unwrap();
        assert_eq!(missing_query["error"]["code"], -32602);
        assert_eq!(missing_query["error"]["message"], "INVALID_PARAMS");
    }

    #[test]
    fn get_asset_signals_redacts_paths_and_blocks_vault() {
        let (_dir, engine) = seed_mcp_fixture();
        let ok = handle(
            &engine,
            json!({
                "jsonrpc": "2.0",
                "id": 4,
                "method": "tools/call",
                "params": {
                    "name": "potags_get_asset_signals",
                    "arguments": { "asset_id": "asset-cam-jan" }
                }
            }),
        )
        .unwrap();
        let payload = parse_text_content(&ok);
        assert!(payload["asset"].get("thumb_rel_path").is_none());
        assert!(payload["asset"].get("abs_path").is_none());
        assert_eq!(payload["files"][0]["rel_path"], "asset://file-asset-cam-jan");
        let signals = payload["signals"].as_array().unwrap();
        assert_eq!(signals.len(), 1);
        assert_eq!(signals[0]["signal_type"], "ocr_text");
        assert!(signals[0].get("payload_json").is_none());

        let blocked = handle(
            &engine,
            json!({
                "jsonrpc": "2.0",
                "id": 5,
                "method": "tools/call",
                "params": {
                    "name": "potags_get_asset_signals",
                    "arguments": { "asset_id": "asset-vault-mar" }
                }
            }),
        )
        .unwrap();
        assert_eq!(blocked["error"]["code"], -32003);
        assert_eq!(blocked["error"]["message"], "ASSET_NOT_FOUND");
    }

    #[test]
    fn list_albums_honors_include_smart_and_hides_vault_albums() {
        let (_dir, engine) = seed_mcp_fixture();
        let resp = handle(
            &engine,
            json!({
                "jsonrpc": "2.0",
                "id": 6,
                "method": "tools/call",
                "params": {
                    "name": "potags_list_albums",
                    "arguments": { "include_smart": false }
                }
            }),
        )
        .unwrap();
        let body = parse_text_content(&resp);
        assert!(body["smart_albums"].as_array().unwrap().is_empty());
        let user_albums = body["user_albums"].as_array().unwrap();
        assert_eq!(user_albums.len(), 1);
        assert_eq!(user_albums[0]["album_id"], "alb-public");
        assert_eq!(user_albums[0]["asset_count"], 1);
    }

    #[test]
    fn notifications_and_malformed_json_handled_cleanly() {
        let (_dir, engine) = seed_mcp_fixture();
        let notif = handle_line(
            &engine,
            r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
        );
        assert!(notif.is_none());

        let bad = handle_line(&engine, "{not-valid-json").unwrap();
        assert_eq!(bad["error"]["code"], -32600);
        assert_eq!(bad["error"]["message"], "INVALID_REQUEST");

        assert_eq!(map_error("INVALID_REQUEST"), (-32600, "INVALID_REQUEST"));
        assert_eq!(map_error("METHOD_NOT_FOUND"), (-32601, "METHOD_NOT_FOUND"));
        assert_eq!(map_error("INVALID_PARAMS"), (-32602, "INVALID_PARAMS"));
        assert_eq!(map_error("LIBRARY_NOT_FOUND"), (-32001, "LIBRARY_NOT_FOUND"));
        assert_eq!(map_error("ASSET_NOT_FOUND"), (-32003, "ASSET_NOT_FOUND"));
        assert_eq!(map_error("VAULT_LOCKED"), (-32004, "VAULT_LOCKED"));
        assert_eq!(
            map_error("SQLite error: no such table /Users/secret/db.sqlite"),
            (-32603, "internal error")
        );
    }
}
