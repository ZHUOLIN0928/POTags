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
    let worker = engine.clone();
    tokio::spawn(async move {
            let mut poll_counter: u64 = 0;
            loop {
                poll_counter = poll_counter.wrapping_add(1);
                let worker = worker.clone();
                let do_root_poll = poll_counter % 8 == 1;
                match tokio::task::spawn_blocking(move || {
                    if do_root_poll {
                        let _ = worker.run_watch_roots_poll();
                    }
                    worker.run_scheduler_background_tick_adaptive()
                }).await.map_err(anyhow::Error::from).and_then(|r| r) {
                    Ok((processed, sleep_ms)) => {
                        let wait = if processed == 0 { sleep_ms.max(1000) } else { sleep_ms };
                        tokio::time::sleep(std::time::Duration::from_millis(wait)).await;
                    }
                    Err(error) => {
                        eprintln!("后台任务失败: {error:#}");
                        tokio::time::sleep(std::time::Duration::from_secs(2)).await;
                    }
                }
            }
    });
    if stdio { rpc::serve_stdio(engine).await } else { rpc::serve_unix(engine,&socket).await }
}
