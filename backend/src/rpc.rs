use crate::engine::Engine;
use anyhow::Result;
use serde::{Deserialize, Serialize};
use serde_json::Value;
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::{UnixListener, UnixStream},
    sync::{mpsc, Semaphore},
};

const MAX_RPC_LINE_BYTES: usize = 8 * 1024 * 1024;
const MAX_CONCURRENT_RPC: usize = 16;

#[derive(Debug, Deserialize)]
pub struct Request {
    pub jsonrpc: Option<String>,
    #[serde(default)]
    pub id: Value,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

#[derive(Debug, Serialize)]
pub struct Response {
    pub jsonrpc: &'static str,
    pub id: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<ErrorObject>,
}

#[derive(Debug, Serialize)]
pub struct ErrorObject {
    pub code: i32,
    pub message: String,
}

pub fn dispatch(engine: &Engine, request: Request) -> Response {
    let id = request.id.clone();
    if let Some(version) = request.jsonrpc.as_deref() {
        if version != "2.0" {
            return error_response(id, -32600, "不支持的 JSON-RPC 版本");
        }
    }

    let method_name = request.method.clone();
    let outcome: Result<Value> = (|| match method_name.as_str() {
        "system.ping" => Ok(engine.system_ping()),
        "events.subscribe" => Ok(serde_json::json!({"subscribed": true})),
        "places.points" => engine.places_points(request.params),
        "library.create" => engine.library_create(serde_json::from_value(request.params)?),
        "library.mount_root" => engine.mount_root(serde_json::from_value(request.params)?),
        "library.merge" => engine.merge(serde_json::from_value(request.params)?),
        "library.unmerge" => engine.unmerge(serde_json::from_value(request.params)?),
        "library.export_index" => engine.export_index(serde_json::from_value(request.params)?),
        "library.import_remap" => engine.import_remap(serde_json::from_value(request.params)?),
        "assets.list" => engine.assets_list(serde_json::from_value(request.params)?),
        "assets.detail" => engine.asset_detail(serde_json::from_value(request.params)?),
        "assets.backup_audit" => engine.backup_audit(serde_json::from_value(request.params)?),
        "assets.upsert_signal" => engine.upsert_signal(request.params),
        "search.query" => {
            let phase = request
                .params
                .get("phase")
                .and_then(Value::as_str)
                .unwrap_or("all")
                .to_string();
            engine.search_with_phase(serde_json::from_value(request.params)?, &phase)
        }
        "albums.list" => engine.albums(serde_json::from_value(request.params)?),
        "jobs.status" => engine.jobs_status(serde_json::from_value(request.params)?),
        "jobs.set_policy" => engine.set_policy(serde_json::from_value(request.params)?),
        "export.create" => engine.export_create(serde_json::from_value(request.params)?),
        "export.start_resumable" => engine.start_resumable_export(serde_json::from_value(request.params)?),
        "export.list_resumable" => engine.list_resumable_exports(serde_json::from_value(request.params)?),
        "export.resume" => engine.resume_export(serde_json::from_value(request.params)?),
        "export.dismiss" => engine.dismiss_export(serde_json::from_value(request.params)?),
        "export.restore_encrypted" => engine.restore(serde_json::from_value(request.params)?),
        "vault.status" => engine.vault_status(request.params),
        "vault.setup" => engine.vault_setup(request.params),
        "vault.unlock" => engine.vault_unlock(request.params),
        "vault.lock" => engine.vault_lock(request.params),
        "vault.change_passphrase" => engine.vault_change_passphrase(request.params),
        "vault.move_in" => engine.vault_move_in(request.params),
        "vault.move_out" => engine.vault_move_out(request.params),
        "vault.list" => engine.vault_list(request.params),
        "vault.preview" => engine.vault_preview(request.params),
        "vault.generate_recovery_key" => {
            let lib_id = crate::vault_ops::req_str(&request.params, "library_id")?;
            Ok(serde_json::to_value(engine.generate_recovery_key(lib_id)?)?)
        }
        "vault.rotate_recovery_key" => {
            let lib_id = crate::vault_ops::req_str(&request.params, "library_id")?;
            Ok(serde_json::to_value(engine.rotate_recovery_key(lib_id)?)?)
        }
        "vault.recover_passphrase" => {
            let lib_id = crate::vault_ops::req_str(&request.params, "library_id")?;
            let recovery_key = crate::vault_ops::req_str(&request.params, "recovery_key")?;
            let new_passphrase = crate::vault_ops::req_str(&request.params, "new_passphrase")?;
            Ok(serde_json::to_value(
                engine.recover_passphrase_with_recovery_key(lib_id, recovery_key, new_passphrase)?,
            )?)
        }
        "clock.preview" => engine.clock_preview(serde_json::from_value(request.params)?),
        "clock.apply" => engine.clock_apply(serde_json::from_value(request.params)?),
        "clock.undo" => engine.clock_undo(serde_json::from_value(request.params)?),
        "clock.history" => engine.clock_history(serde_json::from_value(request.params)?),
        "assets.batch_edit" => engine.assets_batch_edit(request.params),
        "assets.batch_undo_preview" => engine.assets_batch_undo_preview(request.params),
        "assets.batch_undo" => engine.assets_batch_undo(request.params),
        "assets.update" => engine.assets_update(request.params),
        "assets.trash" => engine.assets_trash(request.params),
        "assets.restore" => engine.assets_restore(request.params),
        "albums.create" => engine.albums_create(request.params),
        "albums.rename" => engine.albums_rename(request.params),
        "albums.delete" => engine.albums_delete(request.params),
        "albums.add_assets" => engine.albums_add_assets(request.params),
        "albums.remove_assets" => engine.albums_remove_assets(request.params),
        "people.list" => engine.people_list(request.params),
        "people.assets" => engine.people_assets(request.params),
        "people.update" => engine.people_update(request.params),
        "people.review_candidates" => engine.people_review_candidates(request.params),
        "people.review_decision" => engine.people_review_decision(request.params),
        "library.list" => engine.library_list(),
        "library.rename" => engine.library_rename(request.params),
        "library.list_roots" => engine.library_list_roots(request.params),
        "library.remove_root" => engine.library_remove_root(request.params),
        "library.clear_index" => engine.library_clear_index(request.params),
        "library.rescan_root" => engine.library_rescan_root(request.params),
        "jobs.toggle_pause" => engine.jobs_toggle_pause(request.params),
        "jobs.retry" => engine.jobs_retry(request.params),
        "jobs.reanalyze" => engine.jobs_reanalyze(request.params),
        "jobs.prioritize" => engine.jobs_prioritize(request.params),
        "jobs.set_performance" => engine.set_performance_config(request.params),
        _ => Err(anyhow::anyhow!("METHOD_NOT_FOUND")),
    })();

    match outcome {
        Ok(result) => {
            if matches!(
                method_name.as_str(),
                "library.mount_root"
                    | "library.rescan_root"
                    | "jobs.set_policy"
                    | "jobs.toggle_pause"
                    | "jobs.retry"
                    | "jobs.reanalyze"
                    | "jobs.prioritize"
                    | "jobs.set_performance"
            ) {
                if matches!(
                    method_name.as_str(),
                    "library.mount_root" | "library.rescan_root" | "jobs.toggle_pause" | "jobs.retry"
                ) {
                    crate::scheduler::reset_scan_resume_throttle();
                }
                engine.notify_scheduler();
                engine.emit_event("events.jobs_changed", serde_json::json!({ "method": method_name }));
            }
            Response {
                jsonrpc: "2.0",
                id,
                result: Some(result),
                error: None,
            }
        }
        Err(error) => {
            let raw = error.to_string();
            let (code, message, log_internal) = map_error_code(&raw);
            if log_internal {
                eprintln!("[potagsd] internal rpc error method={} err={error:#}", method_name);
            }
            error_response(id, code, message)
        }
    }
}

fn map_error_code(raw: &str) -> (i32, &str, bool) {
    match raw {
        "INVALID_REQUEST" => (-32600, "非法请求", false),
        "METHOD_NOT_FOUND" => (-32601, "方法不存在", false),
        _ if raw.starts_with("对时：") => (-32602, raw, false),
        "INVALID_PARAMS" => (-32602, "请求参数不合法", false),
        "LIBRARY_NOT_FOUND" => (-32001, "资源库不存在", false),
        "ROOT_OFFLINE" => (-32002, "目录离线", false),
        "ASSET_NOT_FOUND" => (-32003, "资产不存在", false),
        "VAULT_LOCKED" => (-32004, "隐私库已锁定", false),
        "CRYPTO_AUTH_FAILED" => (-32005, "加密归档认证失败", false),
        "MERGE_CONFLICT" => (-32006, "资源库合并冲突", false),
        _ if raw.contains("missing field")
            || raw.contains("invalid type")
            || raw.contains("unknown variant") => (-32602, raw, false),
        _ => (-32603, "内部错误", true),
    }
}

fn error_response(id: Value, code: i32, message: &str) -> Response {
    Response {
        jsonrpc: "2.0",
        id,
        result: None,
        error: Some(ErrorObject {
            code,
            message: message.to_string(),
        }),
    }
}

pub fn dispatch_line(engine: &Engine, line: &str) -> Response {
    match serde_json::from_str::<Request>(line) {
        Ok(request) => dispatch(engine, request),
        Err(error) => error_response(Value::Null, -32600, &format!("JSON 解析失败: {error}")),
    }
}

enum LineRead {
    Eof,
    Line(String),
    TooLarge,
    InvalidUtf8(String),
}

fn extract_request_id(line: &str) -> Value {
    #[derive(Deserialize)]
    struct IdOnly {
        #[serde(default)]
        id: Value,
    }
    serde_json::from_str::<IdOnly>(line)
        .map(|v| v.id)
        .unwrap_or(Value::Null)
}

async fn read_bounded_line<R: AsyncBufReadExt + Unpin>(
    reader: &mut R,
    max_bytes: usize,
) -> Result<LineRead> {
    let mut buf = Vec::new();
    let mut too_large = false;
    loop {
        let chunk = reader.fill_buf().await?;
        if chunk.is_empty() {
            if too_large {
                return Ok(LineRead::TooLarge);
            }
            if buf.is_empty() {
                return Ok(LineRead::Eof);
            }
            break;
        }
        if let Some(pos) = chunk.iter().position(|&b| b == b'\n') {
            if !too_large && buf.len() + pos + 1 <= max_bytes {
                buf.extend_from_slice(&chunk[..=pos]);
                reader.consume(pos + 1);
                break;
            }
            reader.consume(pos + 1);
            return Ok(LineRead::TooLarge);
        }
        let len = chunk.len();
        if !too_large && buf.len() + len <= max_bytes {
            buf.extend_from_slice(chunk);
        } else {
            too_large = true;
            buf.clear();
        }
        reader.consume(len);
    }
    let line = match String::from_utf8(buf) {
        Ok(s) => s,
        Err(e) => return Ok(LineRead::InvalidUtf8(e.to_string())),
    };
    Ok(LineRead::Line(line))
}

pub async fn serve_unix(engine: Engine, socket_path: &str) -> Result<()> {
    let path = std::path::Path::new(socket_path);
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)?;
        }
    }
    if path.exists() {
        if std::os::unix::net::UnixStream::connect(path).is_ok() {
            return Err(anyhow::anyhow!(
                "another potagsd is already listening on {socket_path}"
            ));
        }
        let _ = std::fs::remove_file(path);
    }
    let listener = UnixListener::bind(path)?;
    #[cfg(unix)]
    std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    let sem = Arc::new(Semaphore::new(MAX_CONCURRENT_RPC));
    eprintln!("[potagsd] listening socket={socket_path}");

    #[cfg(unix)]
    let mut sigterm =
        tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    loop {
        #[cfg(unix)]
        let accepted = tokio::select! {
            res = listener.accept() => res,
            _ = tokio::signal::ctrl_c() => {
                eprintln!("[potagsd] received SIGINT, shutting down");
                break;
            }
            _ = sigterm.recv() => {
                eprintln!("[potagsd] received SIGTERM, shutting down");
                break;
            }
        };
        #[cfg(not(unix))]
        let accepted = tokio::select! {
            res = listener.accept() => res,
            _ = tokio::signal::ctrl_c() => {
                eprintln!("[potagsd] received SIGINT, shutting down");
                break;
            }
        };
        let (stream, _) = accepted?;
        let copy = engine.clone();
        let sem_copy = sem.clone();
        tokio::spawn(async move {
            let _ = handle_stream(copy, stream, sem_copy).await;
        });
    }
    let _ = std::fs::remove_file(path);
    Ok(())
}

pub async fn serve_stdio(engine: Engine) -> Result<()> {
    let stdin = tokio::io::stdin();
    let mut reader = BufReader::new(stdin);
    let mut stdout = tokio::io::BufWriter::new(tokio::io::stdout());
    let sem = Arc::new(Semaphore::new(MAX_CONCURRENT_RPC));
    loop {
        let line = match read_bounded_line(&mut reader, MAX_RPC_LINE_BYTES).await {
            Ok(LineRead::Eof) => break,
            Ok(LineRead::TooLarge) => {
                let response = error_response(Value::Null, -32600, "请求行超过 8 MiB 上限");
                stdout
                    .write_all(serde_json::to_string(&response)?.as_bytes())
                    .await?;
                stdout.write_all(b"\n").await?;
                stdout.flush().await?;
                continue;
            }
            Ok(LineRead::Line(l)) => l,
            Ok(LineRead::InvalidUtf8(e)) => {
                let response = error_response(Value::Null, -32600, &format!("UTF-8 解码失败: {e}"));
                stdout
                    .write_all(serde_json::to_string(&response)?.as_bytes())
                    .await?;
                stdout.write_all(b"\n").await?;
                stdout.flush().await?;
                continue;
            }
            Err(e) => {
                eprintln!("[potagsd] stdio read error: {e}");
                break;
            }
        };
        if line.trim().is_empty() {
            continue;
        }
        let req_id = extract_request_id(&line);
        let engine_copy = engine.clone();
        let line_owned = line;
        let _permit = sem.acquire().await.map_err(|e| anyhow::anyhow!("{e}"))?;
        let response = tokio::task::spawn_blocking(move || dispatch_line(&engine_copy, &line_owned))
            .await
            .unwrap_or_else(|e| {
                eprintln!("[potagsd] stdio task join error: {e}");
                error_response(req_id, -32603, "内部调度失败")
            });
        stdout
            .write_all(serde_json::to_string(&response)?.as_bytes())
            .await?;
        stdout.write_all(b"\n").await?;
        stdout.flush().await?;
    }
    Ok(())
}

async fn handle_stream(engine: Engine, stream: UnixStream, sem: Arc<Semaphore>) -> Result<()> {
    let (read, mut write) = stream.into_split();
    let mut reader = BufReader::new(read);
    let (tx, mut rx) = mpsc::channel::<String>(64);
    let writer_task = tokio::spawn(async move {
        while let Some(payload) = rx.recv().await {
            if write.write_all(payload.as_bytes()).await.is_err()
                || write.write_all(b"\n").await.is_err()
                || write.flush().await.is_err()
            {
                break;
            }
        }
    });

    let mut subscribed = false;
    let mut sub_handle: Option<tokio::task::JoinHandle<()>> = None;

    loop {
        let line = match read_bounded_line(&mut reader, MAX_RPC_LINE_BYTES).await {
            Ok(LineRead::Eof) => break,
            Ok(LineRead::TooLarge) => {
                let payload = serde_json::to_string(&error_response(
                    Value::Null,
                    -32600,
                    "请求行超过 8 MiB 上限",
                ))?;
                if tx.send(payload).await.is_err() {
                    break;
                }
                continue;
            }
            Ok(LineRead::InvalidUtf8(e)) => {
                let payload = serde_json::to_string(&error_response(
                    Value::Null,
                    -32600,
                    &format!("UTF-8 解码失败: {e}"),
                ))?;
                if tx.send(payload).await.is_err() {
                    break;
                }
                continue;
            }
            Ok(LineRead::Line(l)) => l,
            Err(e) => {
                eprintln!("[potagsd] unix stream read error: {e}");
                break;
            }
        };
        if line.trim().is_empty() {
            continue;
        }
        if let Ok(req) = serde_json::from_str::<Request>(&line) {
            if req.method == "events.subscribe" {
                let valid_ver = req.jsonrpc.as_deref().is_none_or(|v| v == "2.0");
                let resp = if valid_ver {
                    Response {
                        jsonrpc: "2.0",
                        id: req.id,
                        result: Some(serde_json::json!({"subscribed": true})),
                        error: None,
                    }
                } else {
                    error_response(req.id, -32600, "不支持的 JSON-RPC 版本")
                };
                if tx.send(serde_json::to_string(&resp)?).await.is_err() {
                    break;
                }
                if valid_ver && !subscribed {
                    subscribed = true;
                    let mut event_rx = engine.event_tx.subscribe();
                    let event_tx_out = tx.clone();
                    sub_handle = Some(tokio::spawn(async move {
                        loop {
                            match event_rx.recv().await {
                                Ok(msg) => {
                                    if event_tx_out.send(msg).await.is_err() {
                                        break;
                                    }
                                }
                                Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                                Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                            }
                        }
                    }));
                }
                continue;
            }
        }
        let Ok(permit) = sem.clone().acquire_owned().await else {
            break;
        };
        let engine_copy = engine.clone();
        let tx_copy = tx.clone();
        tokio::spawn(async move {
            let _permit = permit;
            let req_id = extract_request_id(&line);
            let response =
                tokio::task::spawn_blocking(move || dispatch_line(&engine_copy, &line))
                    .await
                    .unwrap_or_else(|e| {
                        eprintln!("[potagsd] rpc task join error: {e}");
                        error_response(req_id, -32603, "内部调度失败")
                    });
            if let Ok(payload) = serde_json::to_string(&response) {
                let _ = tx_copy.send(payload).await;
            }
        });
    }
    if let Some(h) = sub_handle.take() {
        h.abort();
    }
    drop(tx);
    let _ = writer_task.await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dispatch_supports_events_subscribe_and_places_points() {
        let eng = Engine::memory().unwrap();
        let sub = dispatch(
            &eng,
            Request {
                jsonrpc: Some("2.0".into()),
                id: serde_json::json!(1),
                method: "events.subscribe".into(),
                params: Value::Null,
            },
        );
        assert_eq!(sub.result.unwrap()["subscribed"], true);

        let lib = eng
            .library_create(crate::models::LibraryCreateParams {
                name: "PlacesTest".into(),
                db_dir: ".".into(),
                initial_root_paths: vec![],
            })
            .unwrap()["library_id"]
            .as_str()
            .unwrap()
            .to_string();
        let pts = dispatch(
            &eng,
            Request {
                jsonrpc: Some("2.0".into()),
                id: serde_json::json!(2),
                method: "places.points".into(),
                params: serde_json::json!({ "library_id": lib }),
            },
        );
        assert_eq!(pts.result.unwrap()["total_count"], 0);
    }

    #[tokio::test]
    async fn read_bounded_line_distinguishes_invalid_utf8_from_eof() {
        let raw: &[u8] = &[0xff, 0xfe, b'\n'];
        let mut reader = BufReader::new(raw);
        let first = read_bounded_line(&mut reader, 1024).await.unwrap();
        assert!(matches!(first, LineRead::InvalidUtf8(_)));
        let second = read_bounded_line(&mut reader, 1024).await.unwrap();
        assert!(matches!(second, LineRead::Eof));
    }
}
