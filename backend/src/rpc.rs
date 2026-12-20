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

    let outcome: Result<Value> = (|| match request.method.as_str() {
        "system.ping" => Ok(engine.system_ping()),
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
        "library.list_roots" => engine.library_list_roots(request.params),
        "library.remove_root" => engine.library_remove_root(request.params),
        "library.clear_index" => engine.library_clear_index(request.params),
        "library.rescan_root" => engine.library_rescan_root(request.params),
        "jobs.toggle_pause" => engine.jobs_toggle_pause(request.params),
        "jobs.retry" => engine.jobs_retry(request.params),
        "jobs.reanalyze" => engine.jobs_reanalyze(request.params),
        "jobs.set_performance" => engine.set_performance_config(request.params),
        _ => Err(anyhow::anyhow!("METHOD_NOT_FOUND")),
    })();

    match outcome {
        Ok(result) => Response {
            jsonrpc: "2.0",
            id,
            result: Some(result),
            error: None,
        },
        Err(error) => {
            let raw = error.to_string();
            let (code, message, log_internal) = map_error_code(&raw);
            if log_internal {
                eprintln!("[potagsd] internal rpc error method={} err={error:#}", request.method);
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
    let line = String::from_utf8(buf).map_err(|e| anyhow::anyhow!("INVALID_UTF8: {e}"))?;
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
            Err(e) => {
                let response = error_response(Value::Null, -32600, &format!("读取失败: {e}"));
                stdout
                    .write_all(serde_json::to_string(&response)?.as_bytes())
                    .await?;
                stdout.write_all(b"\n").await?;
                stdout.flush().await?;
                continue;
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
            Ok(LineRead::Line(l)) => l,
            Err(e) => {
                let payload = serde_json::to_string(&error_response(
                    Value::Null,
                    -32600,
                    &format!("读取失败: {e}"),
                ))?;
                if tx.send(payload).await.is_err() {
                    break;
                }
                continue;
            }
        };
        if line.trim().is_empty() {
            continue;
        }
        let engine_copy = engine.clone();
        let tx_copy = tx.clone();
        let sem_copy = sem.clone();
        tokio::spawn(async move {
            let req_id = extract_request_id(&line);
            let Ok(_permit) = sem_copy.acquire_owned().await else {
                return;
            };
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
    drop(tx);
    let _ = writer_task.await;
    Ok(())
}
