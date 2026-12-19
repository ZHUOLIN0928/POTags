use crate::engine::Engine;
use anyhow::Result;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::{UnixListener, UnixStream},
};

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
            let (code, message) = map_error_code(&raw);
            error_response(id, code, message)
        }
    }
}

fn map_error_code(raw: &str) -> (i32, &str) {
    match raw {
        "INVALID_REQUEST" => (-32600, "非法请求"),
        "METHOD_NOT_FOUND" => (-32601, "方法不存在"),
        _ if raw.starts_with("对时：") => (-32602, raw),
        "INVALID_PARAMS" => (-32602, "请求参数不合法"),
        "LIBRARY_NOT_FOUND" => (-32001, "资源库不存在"),
        "ROOT_OFFLINE" => (-32002, "目录离线"),
        "ASSET_NOT_FOUND" => (-32003, "资产不存在"),
        "VAULT_LOCKED" => (-32004, "隐私库已锁定"),
        "CRYPTO_AUTH_FAILED" => (-32005, "加密归档认证失败"),
        "MERGE_CONFLICT" => (-32006, "资源库合并冲突"),
        _ if raw.contains("missing field")
            || raw.contains("invalid type")
            || raw.contains("unknown variant") => (-32602, raw),
        _ => (-32603, raw),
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

pub async fn serve_unix(engine: Engine, socket_path: &str) -> Result<()> {
    if let Some(parent) = std::path::Path::new(socket_path).parent() {
        if !parent.as_os_str().is_empty() {
            std::fs::create_dir_all(parent)?;
        }
    }
    let _ = std::fs::remove_file(socket_path);
    let listener = UnixListener::bind(socket_path)?;
    eprintln!("[potagsd] listening socket={socket_path}");
    loop {
        let (stream, _) = listener.accept().await?;
        let copy = engine.clone();
        tokio::spawn(async move {
            let _ = handle_stream(copy, stream).await;
        });
    }
}

pub async fn serve_stdio(engine: Engine) -> Result<()> {
    let stdin = tokio::io::stdin();
    let mut lines = BufReader::new(stdin).lines();
    let mut stdout = tokio::io::BufWriter::new(tokio::io::stdout());
    while let Some(line) = lines.next_line().await? {
        if line.trim().is_empty() {
            continue;
        }
        let engine_copy = engine.clone();
        let line_owned = line;
        let response = tokio::task::spawn_blocking(move || dispatch_line(&engine_copy, &line_owned))
            .await
            .unwrap_or_else(|e| error_response(Value::Null, -32603, &format!("内部调度失败: {e}")));
        stdout
            .write_all(serde_json::to_string(&response)?.as_bytes())
            .await?;
        stdout.write_all(b"\n").await?;
        stdout.flush().await?;
    }
    Ok(())
}

async fn handle_stream(engine: Engine, stream: UnixStream) -> Result<()> {
    let (read, mut write) = stream.into_split();
    let mut lines = BufReader::new(read).lines();
    while let Some(line) = lines.next_line().await? {
        if line.trim().is_empty() {
            continue;
        }
        let engine_copy = engine.clone();
        let line_owned = line;
        let response = tokio::task::spawn_blocking(move || dispatch_line(&engine_copy, &line_owned))
            .await
            .unwrap_or_else(|e| error_response(Value::Null, -32603, &format!("内部调度失败: {e}")));
        write
            .write_all(serde_json::to_string(&response)?.as_bytes())
            .await?;
        write.write_all(b"\n").await?;
        write.flush().await?;
    }
    Ok(())
}
