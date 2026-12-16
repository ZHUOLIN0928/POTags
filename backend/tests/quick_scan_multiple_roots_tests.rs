//! Two interrupted scans in one library must remain independently retryable.
#![cfg(unix)]

use potags_core::{job_checkpoints::resume_interrupted_scans, rpc, Engine};
use rusqlite::Connection;
use serde_json::{json, Value};
use std::{
    ffi::OsString,
    fs,
    os::unix::{ffi::OsStringExt, fs::PermissionsExt},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

fn call(engine: &Engine, method: &str, args: Value) -> Value {
    let req = json!({"jsonrpc":"2.0","method":method,"params":args,"id":1});
    let reply = rpc::dispatch_line(engine, &req.to_string());
    assert!(reply.error.is_none(), "{method}: {:?}", reply.error);
    reply.result.unwrap()
}

fn block_file(root: &Path, payload: &[u8]) -> anyhow::Result<Option<PathBuf>> {
    let path = root.join(OsString::from_vec(b"bad-\xff.jpg".to_vec()));
    if fs::write(&path, payload).is_ok() {
        return Ok(Some(path));
    }
    let path = root.join("denied.jpg");
    fs::write(&path, payload)?;
    fs::set_permissions(&path, fs::Permissions::from_mode(0o000))?;
    Ok(fs::File::open(&path).is_err().then_some(path))
}

fn status(db: &Connection, job: &str) -> anyhow::Result<String> {
    Ok(db.query_row(
        "SELECT status FROM background_jobs WHERE job_id=?1",
        [job],
        |r| r.get(0),
    )?)
}

fn await_completion(db: &Connection, job: &str) -> anyhow::Result<()> {
    let start = Instant::now();
    while status(db, job)? != "completed" && start.elapsed() < Duration::from_secs(5) {
        std::thread::sleep(Duration::from_millis(5));
    }
    assert_eq!(status(db, job)?, "completed");
    Ok(())
}

fn checkpoints(db: &Connection, lib: &str) -> anyhow::Result<Vec<(String, String, String)>> {
    let mut stmt = db.prepare(
        "SELECT json_extract(cursor_json,'$.scan_job_id'), json_extract(cursor_json,'$.root_id'), phase
         FROM job_checkpoints WHERE library_id=?1 AND (job_type='quick_scan' OR job_type LIKE 'quick_scan:%')",
    )?;
    let rows = stmt.query_map([lib], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
    Ok(rows.collect::<rusqlite::Result<_>>()?)
}

#[test]
fn incomplete_roots_resume_independently_with_new_and_legacy_checkpoints() -> anyhow::Result<()> {
    for legacy_first in [false, true] {
        let dir = tempfile::tempdir()?;
        let first = dir.path().join("first");
        let second = dir.path().join("second");
        fs::create_dir(&first)?;
        fs::create_dir(&second)?;
        fs::write(first.join("existing.jpg"), b"original first")?;
        fs::write(second.join("existing.jpg"), b"original second")?;
        let Some(first_blocked) = block_file(&first, b"missing first")? else {
            return Ok(());
        };
        let Some(second_blocked) = block_file(&second, b"missing second")? else {
            return Ok(());
        };
        let db_path = dir.path().join("library.sqlite");
        let engine = Engine::open(&db_path)?;
        let created = call(
            &engine,
            "library.create",
            json!({"name":"Same gallery","initial_root_paths":[first],"db_dir":dir.path()}),
        );
        let lib = created["library_id"].as_str().unwrap();
        let first_id = created["watch_root_ids"][0].as_str().unwrap();
        let first_job = created["initial_scan_job_id"].as_str().unwrap();
        let db = Connection::open(&db_path)?;
        db.busy_timeout(Duration::from_secs(5))?;
        assert_eq!(status(&db, first_job)?, "failed");
        assert_eq!(checkpoints(&db, lib)?.len(), 1);
        if legacy_first {
            // Recreate the legacy persisted key without changing the cursor or its ownership.
            assert_eq!(
                db.execute(
                    "UPDATE job_checkpoints SET job_type='quick_scan'
                     WHERE library_id=?1 AND json_extract(cursor_json,'$.scan_job_id')=?2",
                    [lib, first_job],
                )?,
                1
            );
        }
        let mounted = call(&engine, "library.mount_root", json!({"library_id":lib,"abs_path":second}));
        let second_id = mounted["root_id"].as_str().unwrap();
        let second_job = mounted["scan_job_id"].as_str().unwrap();
        assert_ne!(first_job, second_job);
        assert_ne!(first_id, second_id);
        assert_eq!(status(&db, second_job)?, "failed");
        let first_failed = (first_job.to_owned(), first_id.to_owned(), "failed".to_owned());
        let second_failed = (second_job.to_owned(), second_id.to_owned(), "failed".to_owned());
        let both = checkpoints(&db, lib)?;
        assert_eq!(both.len(), 2);
        assert!(both.contains(&first_failed) && both.contains(&second_failed));

        // Finish the second mount first. It must neither requeue nor delete the first cursor.
        for (root, blocked, job, root_id, remaining) in [
            (&second, second_blocked, second_job, second_id, vec![first_failed]),
            (&first, first_blocked, first_job, first_id, vec![]),
        ] {
            fs::set_permissions(&blocked, fs::Permissions::from_mode(0o600))?;
            fs::rename(&blocked, root.join("recovered.jpg"))?;
            let retry = call(&engine, "jobs.retry", json!({"job_id":job}));
            assert_eq!(retry["status"], "queued");
            let reopened = Engine::open(&db_path)?;
            assert_eq!(resume_interrupted_scans(&reopened), 1);
            await_completion(&db, job)?;
            assert_eq!(checkpoints(&db, lib)?, remaining);
            assert_eq!(
                db.query_row(
                    "SELECT COUNT(*) FROM file_instances WHERE watch_root_id=?1",
                    [root_id],
                    |r| r.get::<_, i64>(0)
                )?,
                2
            );
            if job == second_job {
                assert_eq!(status(&db, first_job)?, "failed");
            }
        }
        assert_eq!(fs::read(first.join("recovered.jpg"))?, b"missing first");
        assert_eq!(fs::read(second.join("recovered.jpg"))?, b"missing second");
    }
    Ok(())
}

#[test]
fn paused_mounts_do_not_read_until_resume_and_detach_cancels_only_its_scan() -> anyhow::Result<()> {
    let dir = tempfile::tempdir()?;
    let first = dir.path().join("first");
    let second = dir.path().join("second");
    fs::create_dir(&first)?;
    fs::create_dir(&second)?;
    fs::write(first.join("keep.jpg"), b"detached original")?;
    fs::write(second.join("keep.jpg"), b"attached original")?;
    let db_path = dir.path().join("library.sqlite");
    let engine = Engine::open(&db_path)?;
    let created = call(
        &engine,
        "library.create",
        json!({"name":"Paused gallery","initial_root_paths":[],"db_dir":dir.path()}),
    );
    let lib = created["library_id"].as_str().unwrap();
    call(&engine, "jobs.set_policy", json!({"library_id":lib,"policy":"paused"}));
    let a = call(&engine, "library.mount_root", json!({"library_id":lib,"abs_path":first}));
    let b = call(&engine, "library.mount_root", json!({"library_id":lib,"abs_path":second}));
    let a_job = a["scan_job_id"].as_str().unwrap();
    let a_root = a["root_id"].as_str().unwrap();
    let b_job = b["scan_job_id"].as_str().unwrap();
    let b_root = b["root_id"].as_str().unwrap();
    let db = Connection::open(&db_path)?;
    db.busy_timeout(Duration::from_secs(5))?;
    let count = || db.query_row("SELECT COUNT(*) FROM file_instances", [], |r| r.get::<_, i64>(0));
    assert_eq!(count()?, 0);
    let both = checkpoints(&db, lib)?;
    assert_eq!(both.len(), 2);
    let a_cursor = (a_job.to_owned(), a_root.to_owned(), "scanning".to_owned());
    let b_cursor = (b_job.to_owned(), b_root.to_owned(), "scanning".to_owned());
    assert!(both.contains(&a_cursor) && both.contains(&b_cursor));
    for job in [a_job, b_job] {
        assert!(matches!(status(&db, job)?.as_str(), "paused" | "queued"));
    }

    drop(engine);
    let engine = Engine::open(&db_path)?;
    assert_eq!(resume_interrupted_scans(&engine), 0);
    let removed = call(&engine, "library.remove_root", json!({"library_id":lib,"root_id":a_root}));
    assert_eq!(removed["removed_root_id"], a_root);
    assert_eq!(status(&db, a_job)?, "completed");
    assert_eq!(checkpoints(&db, lib)?, vec![b_cursor]);
    assert_eq!(resume_interrupted_scans(&engine), 0);
    engine.run_watch_roots_poll()?;
    assert_eq!(count()?, 0);

    // A detached root is no longer retryable; resuming the library only starts the sibling.
    let retry = json!({"jsonrpc":"2.0","method":"jobs.retry","params":{"job_id":a_job},"id":1});
    assert_eq!(rpc::dispatch_line(&engine, &retry.to_string()).error.unwrap().code, -32602);
    call(&engine, "jobs.set_policy", json!({"library_id":lib,"policy":"immediate"}));
    assert_eq!(resume_interrupted_scans(&engine), 1);
    await_completion(&db, b_job)?;
    assert_eq!(count()?, 1);
    assert_eq!(
        db.query_row("SELECT watch_root_id FROM file_instances", [], |r| r.get::<_, String>(0))?,
        b_root
    );
    assert!(checkpoints(&db, lib)?.is_empty());
    assert_eq!(status(&db, a_job)?, "completed");
    assert_eq!(fs::read(first.join("keep.jpg"))?, b"detached original");
    assert_eq!(fs::read(second.join("keep.jpg"))?, b"attached original");
    Ok(())
}
