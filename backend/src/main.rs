use anyhow::Result;
use potags_core::{rpc, Engine};

#[tokio::main]
async fn main() -> Result<()> {
    let default_db = std::env::var("HOME")
        .map(|h| format!("{h}/Library/Application Support/POTags/Library/potags.sqlite"))
        .unwrap_or_else(|_| "./.dev/libraries/main/potags.sqlite".into());
    let mut db_path = std::env::var("POTAGS_DB").unwrap_or(default_db);
    let mut socket = std::env::var("POTAGS_SOCKET")
        .unwrap_or_else(|_| std::env::temp_dir().join("potagsd.sock").to_string_lossy().into_owned());
    let mut stdio = false;
    let args: Vec<String> = std::env::args().collect();
    for pair in args.windows(2) { match pair[0].as_str() { "--db" => db_path=pair[1].clone(), "--socket" => socket=pair[1].clone(), _=>{} } }
    if args.iter().any(|x| x == "--stdio") { stdio=true; }
    let model_dir = std::env::var("POTAGS_MODEL_DIR").unwrap_or_else(|_| "(default)".into());
    eprintln!("[potagsd] starting db={db_path} socket={socket} stdio={stdio} model_dir={model_dir}");
    // A separate GUI cannot interpret --db relative to the daemon's working directory.
    let database = if db_path == ":memory:" || db_path.is_empty() || db_path.starts_with("file:") {
        std::path::PathBuf::from(db_path)
    } else {
        std::path::absolute(db_path)?
    };
    let engine = Engine::open(database)?;
    // 独立的目录挂载与增量扫描轮询协程，避免外置盘慢速 IO/重连阻塞分析与缩略图调度
    let root_poller = engine.clone();
    let poller_handle = tokio::spawn(async move {
        while !root_poller.is_shutting_down() {
            let poller = root_poller.clone();
            if let Err(error) = tokio::task::spawn_blocking(move || poller.run_watch_roots_poll())
                .await
                .map_err(anyhow::Error::from)
                .and_then(|r| r)
            {
                eprintln!("目录监听轮询失败: {error:#}");
            }
            if root_poller.is_shutting_down() {
                break;
            }
            tokio::select! {
                _ = root_poller.scheduler_notified() => {}
                _ = tokio::time::sleep(std::time::Duration::from_secs(10)) => {}
            }
        }
    });
    let fast_worker = engine.clone();
    let fast_handle = tokio::spawn(async move {
        while !fast_worker.is_shutting_down() {
            let worker = fast_worker.clone();
            let wait_ms = match tokio::task::spawn_blocking(move || worker.run_fast_lane_tick_adaptive())
                .await
                .map_err(anyhow::Error::from)
                .and_then(|r| r)
            {
                Ok((processed, sleep_ms)) => {
                    if processed == 0 { sleep_ms.max(1000) } else { sleep_ms }
                }
                Err(error) => {
                    eprintln!("快车道后台任务失败: {error:#}");
                    2000
                }
            };
            if fast_worker.is_shutting_down() {
                break;
            }
            tokio::select! {
                _ = fast_worker.scheduler_notified() => {}
                _ = tokio::time::sleep(std::time::Duration::from_millis(wait_ms)) => {}
            }
        }
    });
    let heavy_worker = engine.clone();
    let heavy_handle = tokio::spawn(async move {
        while !heavy_worker.is_shutting_down() {
            let worker = heavy_worker.clone();
            let wait_ms = match tokio::task::spawn_blocking(move || worker.run_heavy_lane_tick_adaptive())
                .await
                .map_err(anyhow::Error::from)
                .and_then(|r| r)
            {
                Ok((processed, sleep_ms)) => {
                    if processed == 0 { sleep_ms.max(1000) } else { sleep_ms }
                }
                Err(error) => {
                    eprintln!("重分析后台任务失败: {error:#}");
                    2000
                }
            };
            if heavy_worker.is_shutting_down() {
                break;
            }
            tokio::select! {
                _ = heavy_worker.scheduler_notified() => {}
                _ = tokio::time::sleep(std::time::Duration::from_millis(wait_ms)) => {}
            }
        }
    });
    let rpc_res = if stdio {
        rpc::serve_stdio(engine.clone()).await
    } else {
        rpc::serve_unix(engine.clone(), &socket).await
    };
    engine.request_shutdown();
    engine.notify_scheduler();
    let _ = tokio::time::timeout(std::time::Duration::from_millis(1500), async {
        let _ = tokio::join!(poller_handle, fast_handle, heavy_handle);
    })
    .await;
    let cleanup_engine = engine.clone();
    let _ = tokio::task::spawn_blocking(move || cleanup_engine.cleanup_on_shutdown()).await;
    rpc_res
}
