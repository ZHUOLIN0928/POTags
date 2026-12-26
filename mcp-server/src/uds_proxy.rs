use anyhow::{anyhow, Result};
use serde_json::{json, Value};
use std::{
    path::PathBuf,
    sync::atomic::{AtomicU64, Ordering},
    time::Duration,
};
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::UnixStream,
};

const CONNECT_TIMEOUT: Duration = Duration::from_millis(500);
const RPC_TIMEOUT: Duration = Duration::from_secs(15);
const MAX_UDS_RESPONSE_BYTES: usize = 16 * 1024 * 1024;

#[derive(Debug)]
pub enum UdsCallError {
    Rpc(String),
    Transport(anyhow::Error),
}

pub struct UdsClient {
    socket_path: PathBuf,
    next_id: AtomicU64,
}

impl UdsClient {
    pub fn new(socket_path: PathBuf) -> Self {
        Self {
            socket_path,
            next_id: AtomicU64::new(1),
        }
    }

    /// Resolves `POTAGS_SOCKET` if explicitly set, or default `potagsd.sock` when
    /// `POTAGS_MCP_USE_DAEMON=1`.
    pub fn configured_socket_path() -> Option<PathBuf> {
        if let Ok(explicit) = std::env::var("POTAGS_SOCKET") {
            let trimmed = explicit.trim();
            if !trimmed.is_empty() {
                return Some(PathBuf::from(trimmed));
            }
        }
        if std::env::var("POTAGS_MCP_USE_DAEMON").ok().as_deref() == Some("1") {
            return Some(std::env::temp_dir().join("potagsd.sock"));
        }
        None
    }

    /// Probes the socket with `system.ping` and returns `db_path` if the daemon reports one.
    pub async fn probe_ping(&self) -> Result<Option<PathBuf>> {
        let res = self
            .call_raw("system.ping", json!({}), CONNECT_TIMEOUT)
            .await
            .map_err(|err| match err {
                UdsCallError::Rpc(msg) => anyhow!("daemon ping rpc error: {msg}"),
                UdsCallError::Transport(e) => e,
            })?;
        let db_path = res
            .get("db_path")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty() && *s != ":memory:")
            .map(PathBuf::from);
        Ok(db_path)
    }

    pub async fn call(&self, method: &str, params: Value) -> std::result::Result<Value, UdsCallError> {
        self.call_raw(method, params, RPC_TIMEOUT).await
    }

    async fn call_raw(
        &self,
        method: &str,
        params: Value,
        io_timeout: Duration,
    ) -> std::result::Result<Value, UdsCallError> {
        let req_id = self.next_id.fetch_add(1, Ordering::Relaxed);
        let payload = serde_json::to_string(&json!({
            "jsonrpc": "2.0",
            "id": req_id,
            "method": method,
            "params": params
        }))
        .map_err(|e| UdsCallError::Transport(e.into()))?;

        let stream = tokio::time::timeout(CONNECT_TIMEOUT, UnixStream::connect(&self.socket_path))
            .await
            .map_err(|_| UdsCallError::Transport(anyhow!("UDS connect timeout")))?
            .map_err(|e| UdsCallError::Transport(e.into()))?;

        let (read_half, mut write_half) = stream.into_split();
        let write_res = tokio::time::timeout(io_timeout, async {
            write_half.write_all(payload.as_bytes()).await?;
            write_half.write_all(b"\n").await?;
            write_half.flush().await
        })
        .await;
        match write_res {
            Ok(Ok(())) => {}
            Ok(Err(e)) => return Err(UdsCallError::Transport(e.into())),
            Err(_) => return Err(UdsCallError::Transport(anyhow!("UDS write timeout"))),
        }

        let mut reader = BufReader::new(read_half);
        let line = tokio::time::timeout(io_timeout, read_bounded_response(&mut reader))
            .await
            .map_err(|_| UdsCallError::Transport(anyhow!("UDS read timeout")))?
            .map_err(UdsCallError::Transport)?;

        let resp: Value =
            serde_json::from_str(&line).map_err(|e| UdsCallError::Transport(e.into()))?;
        if let Some(err) = resp.get("error").filter(|v| !v.is_null()) {
            let code = err.get("code").and_then(Value::as_i64).unwrap_or(-32603);
            let mapped = match code {
                -32600 => "INVALID_REQUEST",
                -32601 => "METHOD_NOT_FOUND",
                -32602 => "INVALID_PARAMS",
                -32001 => "LIBRARY_NOT_FOUND",
                -32003 => "ASSET_NOT_FOUND",
                -32004 => "VAULT_LOCKED",
                _ => "INTERNAL_ERROR",
            };
            return Err(UdsCallError::Rpc(mapped.to_string()));
        }
        Ok(resp.get("result").cloned().unwrap_or(Value::Null))
    }
}

async fn read_bounded_response<R: AsyncBufReadExt + Unpin>(reader: &mut R) -> Result<String> {
    let mut buf = Vec::new();
    loop {
        let chunk = reader.fill_buf().await?;
        if chunk.is_empty() {
            if buf.is_empty() {
                return Err(anyhow!("UDS unexpected EOF"));
            }
            break;
        }
        if let Some(pos) = chunk.iter().position(|&b| b == b'\n') {
            if buf.len() + pos > MAX_UDS_RESPONSE_BYTES {
                return Err(anyhow!("UDS response exceeds size cap"));
            }
            buf.extend_from_slice(&chunk[..pos]);
            reader.consume(pos + 1);
            break;
        }
        let len = chunk.len();
        if buf.len() + len > MAX_UDS_RESPONSE_BYTES {
            return Err(anyhow!("UDS response exceeds size cap"));
        }
        buf.extend_from_slice(chunk);
        reader.consume(len);
    }
    Ok(String::from_utf8(buf)?)
}
