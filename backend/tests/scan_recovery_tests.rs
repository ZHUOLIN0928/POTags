//! Synthetic mounted directories, real database + scheduler recovery path, no original media.
use potags_core::{
    job_checkpoints::{
        load_checkpoint, resume_interrupted_scans, save_checkpoint, ScanCheckpointCursor,
    },
    rpc, Engine,
};
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::{
    fs,
    path::PathBuf,
    time::{Duration, Instant},
};
use tempfile::{tempdir, TempDir};

struct ScanFixture {
    _dir: TempDir,
    db: Connection,
    db_path: PathBuf,
    root: PathBuf,
    library: String,
    cursor: ScanCheckpointCursor,
}

fn call(engine: &Engine, method: &str, params: Value) -> Value {
    let req = json!({"jsonrpc":"2.0","method":method,"params":params,"id":2});
    let reply = rpc::dispatch_line(engine, &req.to_string());
    assert!(reply.error.is_none(), "{method}: {:?}", reply.error);
    reply.result.unwrap()
}

impl ScanFixture {
    fn new() -> anyhow::Result<Self> {
        let dir = tempdir()?;
        let root = dir.path().join("media");
        fs::create_dir(&root)?;
        let root = root.canonicalize()?;
        let db_path = dir.path().join("library.sqlite");
        let engine = Engine::open(&db_path)?;
        let created = call(
            &engine,
            "library.create",
            json!({"name":"Interrupted","initial_root_paths":[root],"db_dir":dir.path()}),
        );
        let library = created["library_id"].as_str().unwrap().to_owned();
        let cursor = ScanCheckpointCursor {
            root_id: created["watch_root_ids"][0].as_str().unwrap().to_owned(),
            abs_path: root.to_string_lossy().into_owned(),
            scan_job_id: created["initial_scan_job_id"].as_str().unwrap().to_owned(),
            remaining_dirs: vec![root.to_string_lossy().into_owned()],
        };
        fs::write(root.join("late.jpg"), b"synthetic image bytes")?;
        let db = Connection::open(&db_path)?;
        db.execute("UPDATE background_jobs SET status='running', processed_items=4, total_items=4 WHERE job_id=?1", [&cursor.scan_job_id])?;
        save_checkpoint(
            &db,
            &library,
            "quick_scan",
            "scanning",
            &serde_json::to_string(&cursor)?,
            4,
            4,
        )?;
        Ok(Self {
            _dir: dir,
            db,
            db_path,
            root,
            library,
            cursor,
        })
    }

    fn status(&self) -> anyhow::Result<String> {
        Ok(self.db.query_row(
            "SELECT status FROM background_jobs WHERE job_id=?1",
            [&self.cursor.scan_job_id],
            |r| r.get(0),
        )?)
    }

    fn count(&self) -> anyhow::Result<i64> {
        Ok(self
            .db
            .query_row("SELECT COUNT(*) FROM file_instances", [], |r| r.get(0))?)
    }

    fn await_status(&self, expected: &str) -> anyhow::Result<()> {
        let start = Instant::now();
        while self.status()? != expected && start.elapsed() < Duration::from_secs(5) {
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(self.status()?, expected);
        Ok(())
    }
}

#[test]
fn paused_job_and_library_skip_checkpoint_until_explicit_resume() -> anyhow::Result<()> {
    let f = ScanFixture::new()?;
    let engine = Engine::open(&f.db_path)?;
    let toggle = || {
        call(
            &engine,
            "jobs.toggle_pause",
            json!({"job_id":f.cursor.scan_job_id}),
        )
    };
    assert_eq!(toggle()["status"], "paused");
    assert_eq!(resume_interrupted_scans(&engine), 0);
    assert_eq!(toggle()["status"], "queued");
    call(
        &engine,
        "jobs.set_policy",
        json!({"library_id":f.library,"policy":"paused"}),
    );
    // A queued row alone is not enough if policy remained paused after a restart.
    f.db.execute(
        "UPDATE background_jobs SET status='queued' WHERE job_id=?1",
        [&f.cursor.scan_job_id],
    )?;
    drop(engine);
    let engine = Engine::open(&f.db_path)?;
    assert_eq!(resume_interrupted_scans(&engine), 0);
    let retry = call(
        &engine,
        "jobs.retry",
        json!({"job_id":f.cursor.scan_job_id}),
    );
    assert_eq!(retry["status"], "paused");
    assert_eq!(f.count()?, 0);
    call(
        &engine,
        "jobs.set_policy",
        json!({"library_id":f.library,"policy":"immediate"}),
    );
    engine.run_scheduler_once()?;
    f.await_status("completed")?;
    assert_eq!(f.count()?, 1);
    assert!(load_checkpoint(&f.db, &f.library, "quick_scan")?.is_none());
    assert_eq!(fs::read(f.root.join("late.jpg"))?, b"synthetic image bytes");
    Ok(())
}

#[test]
fn failed_scan_retries_only_its_own_checkpoint_and_retains_counts() -> anyhow::Result<()> {
    let f = ScanFixture::new()?;
    let engine = Engine::open(&f.db_path)?;
    f.db.execute_batch(
        "CREATE TRIGGER fail_insert BEFORE INSERT ON logical_assets
        BEGIN SELECT RAISE(ABORT,'simulate interrupted write'); END;",
    )?;
    assert_eq!(resume_interrupted_scans(&engine), 1);
    f.await_status("failed")?;
    assert_eq!(f.count()?, 0);
    let checkpoint = load_checkpoint(&f.db, &f.library, "quick_scan")?.unwrap();
    assert_eq!(checkpoint.phase, "failed");
    assert_eq!(resume_interrupted_scans(&engine), 0);
    f.db.execute_batch("DROP TRIGGER fail_insert;")?;
    f.db.execute(
        "INSERT INTO background_jobs(job_id,library_id,job_type,title,status,created_at,updated_at)
         VALUES ('other-job',?1,'quick_scan','other','failed','now','now')",
        [&f.library],
    )?;
    let req = json!({"jsonrpc":"2.0","id":2,"method":"jobs.retry","params":{"job_id":"other-job"}});
    assert_eq!(
        rpc::dispatch_line(&engine, &req.to_string())
            .error
            .unwrap()
            .code,
        -32602
    );
    assert_eq!(
        load_checkpoint(&f.db, &f.library, "quick_scan")?
            .unwrap()
            .phase,
        "failed"
    );
    let retried = call(
        &engine,
        "jobs.retry",
        json!({"job_id":f.cursor.scan_job_id}),
    );
    assert_eq!(retried["status"], "queued");
    let actual = load_checkpoint(&f.db, &f.library, "quick_scan")?.unwrap();
    assert_eq!(actual.cursor_json, checkpoint.cursor_json);
    assert_eq!(actual.phase, "scanning");
    let counts: (i64, i64) = f.db.query_row(
        "SELECT processed_items,total_items FROM background_jobs WHERE job_id=?1",
        [&f.cursor.scan_job_id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    assert_eq!(counts, (4, 4));
    // Reopening after retry should not require another click.
    drop(engine);
    let reopened = Engine::open(&f.db_path)?;
    assert_eq!(resume_interrupted_scans(&reopened), 1);
    f.await_status("completed")?;
    assert_eq!(f.count()?, 1);
    assert_eq!(resume_interrupted_scans(&reopened), 0);
    assert_eq!(
        f.db.query_row(
            "SELECT status FROM background_jobs WHERE job_id='other-job'",
            [],
            |r| r.get::<_, String>(0)
        )?,
        "failed"
    );
    Ok(())
}

#[test]
fn same_path_different_root_does_not_consume_interrupted_scan() -> anyhow::Result<()> {
    let f = ScanFixture::new()?;
    let engine = Engine::open(&f.db_path)?;
    let original = f.root.with_file_name("detached");
    fs::rename(&f.root, &original)?;
    fs::create_dir(&f.root)?;
    fs::write(f.root.join("new.jpg"), b"replacement volume")?;
    assert_eq!(resume_interrupted_scans(&engine), 0);
    assert_eq!(f.count()?, 0);
    fs::rename(&f.root, f.root.with_file_name("replacement"))?;
    fs::rename(original, &f.root)?;
    f.db.execute(
        "UPDATE watch_roots SET is_online=0 WHERE root_id=?1",
        [&f.cursor.root_id],
    )?;
    assert_eq!(resume_interrupted_scans(&engine), 0);
    engine.sync_watch_roots_online_state(Some(&f.library))?;
    assert_eq!(resume_interrupted_scans(&engine), 1);
    f.await_status("completed")?;
    assert_eq!(f.count()?, 1);
    assert_eq!(
        f.db.query_row(
            "SELECT rel_path FROM file_instances WHERE watch_root_id=?1",
            params![f.cursor.root_id],
            |r| r.get::<_, String>(0)
        )?,
        "late.jpg"
    );
    Ok(())
}

#[test]
fn finishing_another_root_preserves_interrupted_job() -> anyhow::Result<()> {
    let f = ScanFixture::new()?;
    let engine = Engine::open(&f.db_path)?;
    let second = f.root.with_file_name("other");
    fs::create_dir(&second)?;
    let other = call(
        &engine,
        "library.mount_root",
        json!({"library_id":f.library,"abs_path":second}),
    );
    assert_ne!(other["scan_job_id"], f.cursor.scan_job_id);
    let cp = load_checkpoint(&f.db, &f.library, "quick_scan")?.unwrap();
    let cursor: ScanCheckpointCursor = serde_json::from_str(&cp.cursor_json)?;
    assert_eq!(cursor.scan_job_id, f.cursor.scan_job_id);
    assert_eq!(resume_interrupted_scans(&engine), 1);
    f.await_status("completed")?;
    assert_eq!(f.count()?, 1);
    Ok(())
}

#[test]
fn failed_checkpoint_write_rolls_back_every_asset_in_batch() -> anyhow::Result<()> {
    let f = ScanFixture::new()?;
    for n in 0..201 {
        fs::write(f.root.join(format!("{n:03}.jpg")), n.to_string())?;
    }
    f.db.execute_batch(
        "CREATE TRIGGER fail_checkpoint BEFORE INSERT ON job_checkpoints
         BEGIN SELECT RAISE(ABORT,'synthetic checkpoint failure'); END;",
    )?;
    let engine = Engine::open(&f.db_path)?;
    assert_eq!(resume_interrupted_scans(&engine), 1);
    f.await_status("failed")?;
    let cp = load_checkpoint(&f.db, &f.library, "quick_scan")?.unwrap();
    assert_eq!((cp.processed_items, cp.total_items), (4, 4));
    assert_eq!(cp.phase, "failed");
    assert_eq!(f.count()?, 0);
    f.db.execute_batch("DROP TRIGGER fail_checkpoint;")?;
    call(
        &engine,
        "jobs.retry",
        json!({"job_id":f.cursor.scan_job_id}),
    );
    drop(engine);
    let reopened = Engine::open(&f.db_path)?;
    assert_eq!(resume_interrupted_scans(&reopened), 1);
    f.await_status("completed")?;
    assert_eq!(f.count()?, 202);
    assert!(load_checkpoint(&f.db, &f.library, "quick_scan")?.is_none());
    Ok(())
}
