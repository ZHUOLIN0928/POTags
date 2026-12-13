//! Synthetic files and warm filesystem caches, not a media decoding benchmark.
//! cargo run --locked --example scan_poll -- 5000 50000
use anyhow::{ensure, Result};
use potags_core::{models::LibraryCreateParams, Engine};
use rusqlite::Connection;
use std::{
    fs, thread,
    time::{Duration, Instant},
};

fn main() -> Result<()> {
    for arg in std::env::args().skip(1) {
        let n: usize = arg.parse()?;
        ensure!((1..=100_000).contains(&n));
        let temp = tempfile::tempdir()?;
        let root = temp.path().join("synthetic");
        let db = temp.path().join("library.sqlite");
        for i in 0..n {
            let dir = root.join(format!("set-{:04}", i / 100));
            if i % 100 == 0 {
                fs::create_dir_all(&dir)?;
            }
            fs::write(dir.join(format!("{i}.jpg")), format!("synthetic-{i}"))?;
        }
        let t = Instant::now();
        let engine = Engine::open(&db)?;
        engine.library_create(LibraryCreateParams {
            name: "Benchmark".to_owned(),
            db_dir: temp.path().display().to_string(),
            initial_root_paths: vec![root.display().to_string()],
        })?;
        let conn = Connection::open(&db)?;
        while conn.query_row(
            "SELECT status FROM background_jobs WHERE job_type='quick_scan'",
            [],
            |r| r.get::<_, String>(0),
        )? == "running"
        {
            ensure!(t.elapsed().as_secs() < 240, "initial scan timeout");
            thread::sleep(Duration::from_millis(20));
        }
        let mount_ms = t.elapsed().as_millis();
        let count: i64 = conn.query_row("SELECT count(*) FROM file_instances", [], |r| r.get(0))?;
        ensure!(count as usize == n, "incomplete fixture");
        drop(engine);
        drop(conn);
        let mut us = Vec::new();
        for _ in 0..5 {
            let t = Instant::now();
            let reopened = Engine::open(&db)?;
            ensure!(reopened.run_watch_roots_poll()? == 0);
            us.push(t.elapsed().as_micros());
        }
        us.sort();
        println!(
            "{count} files: mount={mount_ms}ms, reopen+poll={us:?}us median={}us",
            us[2]
        );
    }
    Ok(())
}
