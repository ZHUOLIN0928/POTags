mod redact;
mod safety_db;
mod uds_proxy;

use anyhow::{anyhow, Context, Result};
use potags_core::{
    models::{AlbumsListParams, AssetsDetailParams, SearchFilters, SearchQueryParams},
    Engine,
};
use redact::{
    asset_detail_blocked, parse_safety_filter_mode, redact, redact_albums, SafetyFilterMode,
};
use serde_json::{json, Value};
use std::{
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, Ordering},
        Arc,
    },
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use uds_proxy::{UdsCallError, UdsClient};

const MAX_STDIN_LINE_BYTES: usize = 4 * 1024 * 1024;

#[derive(Clone)]
struct McpBackend {
    engine: Option<Engine>,
    db_path: Option<PathBuf>,
    uds: Option<Arc<UdsClient>>,
    last_activity_secs: Arc<AtomicU64>,
}

fn unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn configured_db_path() -> (PathBuf, bool) {
    if let Ok(explicit) = std::env::var("POTAGS_DB") {
        let trimmed = explicit.trim();
        if !trimmed.is_empty() {
            return (PathBuf::from(trimmed), true);
        }
    }
    let path = std::env::var("HOME")
        .map(|h| PathBuf::from(h).join("Library/Application Support/POTags/Library/potags.sqlite"))
        .unwrap_or_else(|_| PathBuf::from("./.dev/libraries/main/potags.sqlite"));
    (path, false)
}

fn open_local_engine(path: &Path) -> Result<Engine> {
    if !path.exists() {
        return Err(anyhow!(
            "POTags database not found at '{}' (set POTAGS_DB to an existing potags.sqlite or launch POTags first)",
            path.display()
        ));
    }
    if path.is_dir() {
        return Err(anyhow!(
            "POTAGS_DB '{}' is a directory, expected a potags.sqlite file",
            path.display()
        ));
    }
    Engine::open_for_mcp(path)
        .with_context(|| format!("failed to open POTags database at '{}' in read-only MCP mode", path.display()))
}

impl McpBackend {
    #[cfg(test)]
    fn from_engine(engine: Engine) -> Self {
        let db = engine.db_path();
        let db_path = (!db.as_os_str().is_empty()
            && db != Path::new(":memory:")
            && db.is_file())
        .then_some(db);
        Self {
            engine: Some(engine),
            db_path,
            uds: None,
            last_activity_secs: Arc::new(AtomicU64::new(unix_secs())),
        }
    }

    async fn open_from_env() -> Result<Self> {
        let (configured_db, explicit_db) = configured_db_path();
        if let Some(socket_path) = UdsClient::configured_socket_path() {
            let client = UdsClient::new(socket_path.clone());
            match client.probe_ping().await {
                Ok(ping_db_path) => {
                    eprintln!("[potags-mcp] connected to potagsd UDS at {}", socket_path.display());
                    let fallback_db = if explicit_db || configured_db.is_file() {
                        Some(configured_db)
                    } else {
                        ping_db_path.filter(|p| p.is_file())
                    };
                    let engine = fallback_db
                        .as_deref()
                        .filter(|p| p.is_file())
                        .and_then(|p| match open_local_engine(p) {
                            Ok(eng) => Some(eng),
                            Err(err) => {
                                eprintln!("[potags-mcp] warning: local fallback DB unavailable ({err:#})");
                                None
                            }
                        });
                    return Ok(Self {
                        engine,
                        db_path: fallback_db,
                        uds: Some(Arc::new(client)),
                        last_activity_secs: Arc::new(AtomicU64::new(unix_secs())),
                    });
                }
                Err(err) => {
                    eprintln!(
                        "[potags-mcp] UDS daemon unreachable at {} ({err:#}), falling back to read-only SQLite",
                        socket_path.display()
                    );
                }
            }
        }

        let engine = open_local_engine(&configured_db)?;
        Ok(Self {
            engine: Some(engine),
            db_path: Some(configured_db),
            uds: None,
            last_activity_secs: Arc::new(AtomicU64::new(unix_secs())),
        })
    }

    fn touch(&self) {
        self.last_activity_secs.store(unix_secs(), Ordering::Relaxed);
    }

    async fn run_local<F>(&self, f: F) -> Result<Value>
    where
        F: FnOnce(&Engine) -> Result<Value> + Send + 'static,
    {
        let eng = self
            .engine
            .clone()
            .ok_or_else(|| anyhow!("POTags database is unavailable"))?;
        tokio::task::spawn_blocking(move || f(&eng)).await?
    }

    async fn call_uds_or_local<F>(&self, method: &str, params: Value, local_fn: F) -> Result<Value>
    where
        F: FnOnce(&Engine) -> Result<Value> + Send + 'static,
    {
        if let Some(client) = &self.uds {
            match client.call(method, params).await {
                Ok(val) => return Ok(val),
                Err(UdsCallError::Rpc(msg)) => return Err(anyhow!(msg)),
                Err(UdsCallError::Transport(err)) => {
                    if self.engine.is_some() {
                        eprintln!(
                            "[potags-mcp] UDS call '{method}' failed ({err:#}), falling back to local SQLite"
                        );
                    } else {
                        return Err(err);
                    }
                }
            }
        }
        self.run_local(local_fn).await
    }

    async fn resolve_library_id(&self, args: &Value) -> Result<String> {
        if let Some(id) = opt_str(args, "library_id") {
            return Ok(id);
        }
        let val = self
            .call_uds_or_local("library.list", json!({}), |eng| {
                Ok(json!({ "default_library_id": eng.default_library_id()? }))
            })
            .await?;
        val.get("default_library_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .ok_or_else(|| anyhow!("LIBRARY_NOT_FOUND"))
    }
}

fn tool_definitions() -> Value {
    let contract: Value = serde_json::from_str(include_str!("../../contracts/mcp/tools_v1.json"))
        .expect("contracts/mcp/tools_v1.json must be valid JSON");
    contract["tools"].clone()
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

async fn filter_search_items(
    backend: &McpBackend,
    items: Vec<Value>,
    safety_mode: SafetyFilterMode,
    limit: usize,
) -> Result<Vec<Value>> {
    let mut visible: Vec<Value> = items
        .into_iter()
        .filter(|item| {
            item.get("vault_state")
                .and_then(Value::as_str)
                .is_none_or(|v| v == "none")
        })
        .collect();

    if let Some(db_path) = backend.db_path.clone() {
        let ids: Vec<String> = visible
            .iter()
            .filter_map(|item| item.get("asset_id").and_then(Value::as_str).map(str::to_string))
            .collect();
        let allowed = tokio::task::spawn_blocking(move || {
            safety_db::filter_allowed_asset_ids(&db_path, &ids, safety_mode)
        })
        .await??;
        visible.retain(|item| {
            item.get("asset_id")
                .and_then(Value::as_str)
                .is_some_and(|id| allowed.contains(id))
        });
    } else if safety_mode != SafetyFilterMode::Off {
        if let Some(client) = &backend.uds {
            let mut safe_items = Vec::with_capacity(visible.len().min(limit));
            for item in visible {
                let Some(asset_id) = item.get("asset_id").and_then(Value::as_str) else {
                    continue;
                };
                match client.call("assets.detail", json!({ "asset_id": asset_id })).await {
                    Ok(detail) if !asset_detail_blocked(&detail, safety_mode) => {
                        safe_items.push(item);
                        if safe_items.len() >= limit {
                            break;
                        }
                    }
                    _ => continue,
                }
            }
            visible = safe_items;
        }
    }

    visible.truncate(limit);
    Ok(visible.into_iter().map(redact).collect())
}

async fn call_tool(backend: &McpBackend, params: &Value) -> Result<Value> {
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
            let safety_mode = parse_safety_filter_mode(&args)?;
            let library_id = backend.resolve_library_id(&args).await?;
            let ai_provenance_kind = opt_str(&args, "ai_provenance_kind").filter(|v| v != "any");
            let date_from = opt_str(&args, "date_from");
            let date_to = opt_str(&args, "date_to");
            let limit = args.get("limit").and_then(Value::as_i64).unwrap_or(12).clamp(1, 50);
            let fetch_limit = if safety_mode == SafetyFilterMode::Off {
                limit
            } else {
                (limit * 2).clamp(limit, 50)
            };

            let uds_params = json!({
                "library_id": library_id,
                "query": query,
                "filters": {
                    "ai_provenance_kind": ai_provenance_kind,
                    "date_from": date_from,
                    "date_to": date_to,
                },
                "limit": fetch_limit,
                "phase": "all",
            });
            let result = backend
                .call_uds_or_local("search.query", uds_params, move |eng| {
                    eng.search(SearchQueryParams {
                        library_id,
                        query,
                        filters: Some(SearchFilters {
                            ai_provenance_kind,
                            media_kind: None,
                            has_ocr: None,
                            date_from,
                            date_to,
                        }),
                        limit: fetch_limit,
                    })
                })
                .await?;
            let raw_items = result
                .get("items")
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            let items = filter_search_items(backend, raw_items, safety_mode, limit as usize).await?;
            text_content(&items)
        }
        "potags_get_asset_signals" => {
            let asset_id = opt_str(&args, "asset_id").ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
            let safety_mode = parse_safety_filter_mode(&args)?;
            if let Some(db_path) = backend.db_path.clone() {
                let id_copy = asset_id.clone();
                let allowed = tokio::task::spawn_blocking(move || {
                    safety_db::is_asset_allowed(&db_path, &id_copy, safety_mode)
                })
                .await??;
                if !allowed {
                    return Err(anyhow!("ASSET_NOT_FOUND"));
                }
            }
            let asset_id_local = asset_id.clone();
            let detail = backend
                .call_uds_or_local(
                    "assets.detail",
                    json!({ "asset_id": asset_id }),
                    move |eng| eng.asset_detail(AssetsDetailParams { asset_id: asset_id_local }),
                )
                .await?;
            if asset_detail_blocked(&detail, safety_mode) {
                return Err(anyhow!("ASSET_NOT_FOUND"));
            }
            text_content(&redact(detail))
        }
        "potags_list_albums" => {
            let library_id = backend.resolve_library_id(&args).await?;
            let include_smart = args.get("include_smart").and_then(Value::as_bool).unwrap_or(true);
            let used_uds = backend.uds.is_some();
            let mut result = backend
                .call_uds_or_local(
                    "albums.list",
                    json!({ "library_id": library_id }),
                    move |eng| eng.albums(AlbumsListParams { library_id }),
                )
                .await?;
            if used_uds {
                if let Some(db_path) = backend.db_path.clone() {
                    result = tokio::task::spawn_blocking(move || {
                        safety_db::filter_albums_by_db(&db_path, result)
                    })
                    .await??;
                }
            }
            if !include_smart {
                if let Some(obj) = result.as_object_mut() {
                    obj.insert("smart_albums".into(), json!([]));
                }
            }
            text_content(&redact_albums(result))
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

async fn handle_request(backend: &McpBackend, request: Value) -> Option<Value> {
    backend.touch();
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
        "tools/call" => call_tool(backend, &params).await,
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

async fn handle_line_async(backend: &McpBackend, line: &str) -> Option<Value> {
    match serde_json::from_str::<Value>(line) {
        Ok(request) => handle_request(backend, request).await,
        Err(_) => Some(error_response(Value::Null, -32600, "INVALID_REQUEST")),
    }
}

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
    let backend = McpBackend::open_from_env().await?;
    if backend.engine.is_some() {
        let activity = Arc::clone(&backend.last_activity_secs);
        // 后台闲时自动释放 SigLIP2 文本会话与向量缓存，避免 MCP 长驻进程永久占用大块内存
        std::thread::spawn(move || loop {
            std::thread::sleep(Duration::from_secs(60));
            potags_core::model_lifecycle::unload_idle_models(Duration::from_secs(120));
            let idle_secs = unix_secs().saturating_sub(activity.load(Ordering::Relaxed));
            if idle_secs >= 120 {
                potags_core::siglip2_vectors::clear_vector_cache();
                potags_core::video_segment_vectors::clear_video_segment_cache();
            }
        });
    }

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
            handle_line_async(&backend, &line).await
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
    use tokio::net::UnixListener;

    fn handle(engine: &Engine, request: Value) -> Option<Value> {
        let rt = tokio::runtime::Runtime::new().unwrap();
        let backend = McpBackend::from_engine(engine.clone());
        rt.block_on(handle_request(&backend, request))
    }

    fn handle_line(engine: &Engine, line: &str) -> Option<Value> {
        let rt = tokio::runtime::Runtime::new().unwrap();
        let backend = McpBackend::from_engine(engine.clone());
        rt.block_on(handle_line_async(&backend, line))
    }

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

    fn seed_mcp_fixture() -> (tempfile::TempDir, PathBuf, Engine) {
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
        (dir, db_path, mcp)
    }

    #[test]
    fn tools_list_matches_tools_v1_contract() {
        let (_dir, _db_path, engine) = seed_mcp_fixture();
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
        let (_dir, _db_path, engine) = seed_mcp_fixture();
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
        assert_no_host_paths(&parsed, &["/Users/", "/Volumes/", "/Users/secret/Photos"]);
        let items = parsed.as_array().unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["asset_id"], "asset-ai-mar");
        assert!(items[0].get("primary_abs_path").is_none());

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
        assert_no_host_paths(&any_parsed, &["/Users/", "/Volumes/", "/Users/secret/Photos"]);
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
        let (_dir, _db_path, engine) = seed_mcp_fixture();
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
        assert_no_host_paths(&payload, &["/Users/", "/Volumes/", "/Users/secret/Photos"]);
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
        let (_dir, _db_path, engine) = seed_mcp_fixture();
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
        assert_no_host_paths(&body, &["/Users/", "/Volumes/", "/Users/secret/Photos"]);
        assert!(body["smart_albums"].as_array().unwrap().is_empty());
        let user_albums = body["user_albums"].as_array().unwrap();
        assert_eq!(user_albums.len(), 1);
        assert_eq!(user_albums[0]["album_id"], "alb-public");
        assert_eq!(user_albums[0]["asset_count"], 1);
    }

    #[test]
    fn safety_filter_mode_enforces_privacy_guard_across_search_and_detail() {
        let (_dir, db_path, engine) = seed_mcp_fixture();
        let conn = Connection::open(&db_path).unwrap();
        let now = "2026-06-01T00:00:00Z";
        // asset-cam-jan: suggestive / sensitive ID with suggest_vault=true
        conn.execute(
            "INSERT INTO asset_signals(
                signal_id, asset_id, signal_type, extractor_name, extractor_version,
                confidence, text_summary, payload_json, created_at, updated_at
             ) VALUES(
                'sig-priv-cam', 'asset-cam-jan', 'exif_extended', 'potags_privacy_guard', '3',
                0.9, '身份证', '{\"nsfw_level\":\"safe\",\"nsfw_score\":0.05,\"has_sensitive_id\":true,\"suggest_vault\":true,\"user_reviewed_safe\":false}',
                ?1, ?1
             )",
            [now],
        )
        .unwrap();
        // asset-ai-mar: explicit high-confidence NSFW
        conn.execute(
            "INSERT INTO asset_signals(
                signal_id, asset_id, signal_type, extractor_name, extractor_version,
                confidence, text_summary, payload_json, created_at, updated_at
             ) VALUES(
                'sig-priv-ai', 'asset-ai-mar', 'exif_extended', 'potags_privacy_guard', '3',
                0.9, '', '{\"nsfw_level\":\"explicit\",\"nsfw_score\":0.94,\"has_sensitive_id\":false,\"suggest_vault\":true,\"user_reviewed_safe\":false}',
                ?1, ?1
             )",
            [now],
        )
        .unwrap();
        drop(conn);

        // Default (strict) blocks both asset-cam-jan and asset-ai-mar
        let strict_search = handle(
            &engine,
            json!({
                "jsonrpc": "2.0", "id": 10, "method": "tools/call",
                "params": { "name": "potags_search_photos", "arguments": { "query": "beach" } }
            }),
        )
        .unwrap();
        assert_eq!(parse_text_content(&strict_search).as_array().unwrap().len(), 0);

        let strict_detail = handle(
            &engine,
            json!({
                "jsonrpc": "2.0", "id": 11, "method": "tools/call",
                "params": { "name": "potags_get_asset_signals", "arguments": { "asset_id": "asset-cam-jan" } }
            }),
        )
        .unwrap();
        assert_eq!(strict_detail["error"]["code"], -32003);
        assert_eq!(strict_detail["error"]["message"], "ASSET_NOT_FOUND");

        // Moderate allows sensitive-ID-only non-explicit asset-cam-jan, blocks explicit asset-ai-mar
        let mod_search = handle(
            &engine,
            json!({
                "jsonrpc": "2.0", "id": 12, "method": "tools/call",
                "params": {
                    "name": "potags_search_photos",
                    "arguments": { "query": "beach", "safety_filter_mode": "moderate" }
                }
            }),
        )
        .unwrap();
        let mod_items = parse_text_content(&mod_search);
        assert_eq!(mod_items.as_array().unwrap().len(), 1);
        assert_eq!(mod_items[0]["asset_id"], "asset-cam-jan");

        // Off allows both non-vault assets, STILL blocks encrypted_vault asset-vault-mar
        let off_search = handle(
            &engine,
            json!({
                "jsonrpc": "2.0", "id": 13, "method": "tools/call",
                "params": {
                    "name": "potags_search_photos",
                    "arguments": { "query": "beach", "safety_filter_mode": "off" }
                }
            }),
        )
        .unwrap();
        assert_eq!(parse_text_content(&off_search).as_array().unwrap().len(), 2);

        let off_vault_detail = handle(
            &engine,
            json!({
                "jsonrpc": "2.0", "id": 14, "method": "tools/call",
                "params": {
                    "name": "potags_get_asset_signals",
                    "arguments": { "asset_id": "asset-vault-mar", "safety_filter_mode": "off" }
                }
            }),
        )
        .unwrap();
        assert_eq!(off_vault_detail["error"]["code"], -32003);

        // Invalid safety_filter_mode rejected cleanly
        let bad_mode = handle(
            &engine,
            json!({
                "jsonrpc": "2.0", "id": 15, "method": "tools/call",
                "params": {
                    "name": "potags_search_photos",
                    "arguments": { "query": "beach", "safety_filter_mode": "relaxed" }
                }
            }),
        )
        .unwrap();
        assert_eq!(bad_mode["error"]["code"], -32602);
        assert_eq!(bad_mode["error"]["message"], "INVALID_PARAMS");
    }

    #[test]
    fn redact_strips_nested_paths_recursively() {
        let raw = json!({
            "asset_id": "a1",
            "primary_abs_path": "/Users/secret/a.jpg",
            "root_abs_path": "/Volumes/ZHUOLIN/Photos",
            "preview_path": "/Users/secret/preview.jpg",
            "nested": {
                "path": "/Users/secret/nested",
                "arr": [{ "abs_path": "/Volumes/Drive/x.png", "thumb_rel_path": "t/1.jpg", "ok": 42 }]
            }
        });
        let redacted = redact(raw);
        assert_no_host_paths(&redacted, &["/Users/", "/Volumes/"]);
        assert_eq!(redacted["nested"]["arr"][0]["ok"], 42);
    }

    #[test]
    fn missing_database_returns_clear_error_message() {
        let dir = tempdir().unwrap();
        let missing = dir.path().join("does-not-exist.sqlite");
        let err = open_local_engine(&missing).err().unwrap().to_string();
        assert!(err.contains("POTags database not found"), "unexpected error: {err}");
    }

    #[tokio::test]
    async fn uds_proxy_redacts_enforces_safety_and_falls_back_when_offline() {
        let (dir, db_path, engine) = seed_mcp_fixture();
        let sock_path = dir.path().join("potagsd.sock");
        let listener = UnixListener::bind(&sock_path).unwrap();
        let server_engine = Engine::open(&db_path).unwrap();

        let server = tokio::spawn(async move {
            loop {
                let Ok((stream, _)) = listener.accept().await else {
                    break;
                };
                let eng = server_engine.clone();
                tokio::spawn(async move {
                    let (read, mut write) = stream.into_split();
                    let mut reader = BufReader::new(read);
                    let mut line = String::new();
                    if reader.read_line(&mut line).await.unwrap() > 0 {
                        let req: Value = serde_json::from_str(&line).unwrap();
                        let id = req["id"].clone();
                        let res = match req["method"].as_str().unwrap() {
                            "system.ping" => eng.system_ping(),
                            "library.list" => eng.library_list().unwrap(),
                            "search.query" => {
                                eng.search(serde_json::from_value(req["params"].clone()).unwrap())
                                    .unwrap()
                            }
                            "assets.detail" => {
                                eng.asset_detail(serde_json::from_value(req["params"].clone()).unwrap())
                                    .unwrap()
                            }
                            "albums.list" => {
                                eng.albums(serde_json::from_value(req["params"].clone()).unwrap())
                                    .unwrap()
                            }
                            _ => json!({}),
                        };
                        let resp = json!({ "jsonrpc": "2.0", "id": id, "result": res });
                        write
                            .write_all(format!("{resp}\n").as_bytes())
                            .await
                            .unwrap();
                        write.flush().await.unwrap();
                    }
                });
            }
        });

        let client = UdsClient::new(sock_path.clone());
        let ping_db = client.probe_ping().await.unwrap();
        assert!(ping_db.is_some());

        let backend = McpBackend {
            engine: Some(engine),
            db_path: Some(db_path),
            uds: Some(Arc::new(client)),
            last_activity_secs: Arc::new(AtomicU64::new(unix_secs())),
        };

        // 1. UDS search.query -> redacted + vault excluded
        let search_resp = handle_request(
            &backend,
            json!({
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": { "name": "potags_search_photos", "arguments": { "query": "beach" } }
            }),
        )
        .await
        .unwrap();
        let search_items = parse_text_content(&search_resp);
        assert_no_host_paths(&search_items, &["/Users/", "/Volumes/", "/Users/secret/Photos"]);
        assert_eq!(search_items.as_array().unwrap().len(), 2);

        // 2. UDS albums.list -> vault albums filtered out via safety_db
        let alb_resp = handle_request(
            &backend,
            json!({
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": { "name": "potags_list_albums", "arguments": { "include_smart": false } }
            }),
        )
        .await
        .unwrap();
        let alb_body = parse_text_content(&alb_resp);
        assert_no_host_paths(&alb_body, &["/Users/", "/Volumes/"]);
        assert_eq!(alb_body["user_albums"].as_array().unwrap().len(), 1);
        assert_eq!(alb_body["user_albums"][0]["album_id"], "alb-public");

        // 3. UDS assets.detail -> non-vault asset redacted, vaulted asset blocked
        let ok_uds_detail = handle_request(
            &backend,
            json!({
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": { "name": "potags_get_asset_signals", "arguments": { "asset_id": "asset-cam-jan" } }
            }),
        )
        .await
        .unwrap();
        let ok_uds_payload = parse_text_content(&ok_uds_detail);
        assert_no_host_paths(&ok_uds_payload, &["/Users/", "/Volumes/", "/Users/secret/Photos"]);
        assert_eq!(
            ok_uds_payload["files"][0]["rel_path"],
            "asset://file-asset-cam-jan"
        );

        let vault_resp = handle_request(
            &backend,
            json!({
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": { "name": "potags_get_asset_signals", "arguments": { "asset_id": "asset-vault-mar" } }
            }),
        )
        .await
        .unwrap();
        assert_eq!(vault_resp["error"]["code"], -32003);

        // Shut down UDS listener and remove socket -> automatic fallback to Engine::open_for_mcp!
        server.abort();
        let _ = std::fs::remove_file(&sock_path);
        let fallback_resp = handle_request(
            &backend,
            json!({
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": { "name": "potags_get_asset_signals", "arguments": { "asset_id": "asset-cam-jan" } }
            }),
        )
        .await
        .unwrap();
        let fallback_payload = parse_text_content(&fallback_resp);
        assert_no_host_paths(&fallback_payload, &["/Users/", "/Volumes/"]);
        assert_eq!(
            fallback_payload["files"][0]["rel_path"],
            "asset://file-asset-cam-jan"
        );
    }

    #[test]
    fn notifications_and_malformed_json_handled_cleanly() {
        let (_dir, _db_path, engine) = seed_mcp_fixture();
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
