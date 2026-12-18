use potags_core::{rpc, Engine};
use rusqlite::Connection;
use serde_json::{json, Value};
use std::fs;
use tempfile::tempdir;

fn call(engine: &Engine, method: &str, params: Value) -> Value {
    let req = json!({"jsonrpc": "2.0", "id": 1, "method": method, "params": params});
    let reply = rpc::dispatch_line(engine, &req.to_string());
    assert!(reply.error.is_none(), "{method}: {:?}", reply.error);
    reply.result.unwrap()
}

fn set_policy(engine: &Engine, library: &str, policy: &str) {
    call(
        engine,
        "jobs.set_policy",
        json!({"library_id":library,"policy":policy}),
    );
}

fn read(engine: &Engine, library: &str) -> Value {
    call(engine, "jobs.status", json!({"library_id":library}))
}

fn toggle(engine: &Engine, job: &str) -> Value {
    call(engine, "jobs.toggle_pause", json!({"job_id":job}))
}

fn pause_all_active_rows(db: &Connection, engine: &Engine, library: &str) -> anyhow::Result<()> {
    let mut stmt = db.prepare(
        "SELECT job_id FROM background_jobs
         WHERE library_id = ?1 AND status IN ('running','queued')",
    )?;
    let rows = stmt
        .query_map([library], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    assert!(!rows.is_empty());
    for job in rows {
        assert_eq!(toggle(engine, &job)["status"], "paused");
    }
    Ok(())
}

fn row_status<'a>(snapshot: &'a Value, job: &str) -> &'a Value {
    &snapshot["jobs"]
        .as_array()
        .unwrap()
        .iter()
        .find(|row| row["job_id"] == job)
        .unwrap()["status"]
}

#[test]
fn individually_paused_rows_do_not_disable_single_job_resume() -> anyhow::Result<()> {
    let dir = tempdir()?;
    let media = dir.path().join("media");
    let path = dir.path().join("db.sqlite");
    fs::create_dir(&media)?;
    fs::write(media.join("a.jpg"), b"synthetic-test")?;
    let engine = Engine::open(&path)?;
    let created = call(
        &engine,
        "library.create",
        json!({"name":"Pause projection","db_dir":dir.path(),"initial_root_paths":[media]}),
    );
    let id = created["library_id"].as_str().unwrap();
    let db = Connection::open(&path)?;
    let job_id = |kind: &str| {
        db.query_row(
            "SELECT job_id FROM background_jobs WHERE library_id = ?1 AND job_type = ?2",
            [id, kind],
            |r| r.get::<_, String>(0),
        )
    };
    let thumbnail = job_id("thumbnail_gen")?;
    let hash = job_id("blake3_hash")?;
    let configured_policy_count: i64 = db.query_row(
        "SELECT COUNT(*) FROM analysis_library_policy WHERE library_id = ?1",
        [id],
        |r| r.get(0),
    )?;
    assert_eq!(configured_policy_count, 0, "exercise a fresh, unconfigured library");

    pause_all_active_rows(&db, &engine, id)?;
    drop(engine);
    let engine = Engine::open(&path)?;
    let paused_rows = read(&engine, id);
    assert_eq!(row_status(&paused_rows, &thumbnail), "paused");
    assert_eq!(row_status(&paused_rows, &hash), "paused");
    assert_eq!(paused_rows["global_policy"], "idle_only");
    assert_eq!(toggle(&engine, &thumbnail)["status"], "queued");
    let resumed_row = read(&engine, id);
    assert_eq!(row_status(&resumed_row, &thumbnail), "queued");
    assert_eq!(row_status(&resumed_row, &hash), "paused");

    set_policy(&engine, id, "auto");
    pause_all_active_rows(&db, &engine, id)?;
    assert_eq!(read(&engine, id)["global_policy"], "auto");

    set_policy(&engine, id, "paused");
    drop(engine);
    let engine = Engine::open(&path)?;
    assert_eq!(read(&engine, id)["global_policy"], "paused");
    Ok(())
}
