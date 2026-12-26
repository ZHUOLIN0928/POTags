use potags_core::{
    rpc::{self, Response},
    Engine,
};
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::{fs, thread};
use tempfile::tempdir;

fn rpc_raw(engine: &Engine, method: &str, params: Value) -> Response {
    let req = json!({ "jsonrpc": "2.0", "id": 1, "method": method, "params": params });
    rpc::dispatch_line(engine, &req.to_string())
}

fn call(engine: &Engine, method: &str, params: Value) -> Value {
    let reply = rpc_raw(engine, method, params);
    assert!(reply.error.is_none(), "{method} failed: {:?}", reply.error);
    reply.result.unwrap()
}

fn find_video_job<'a>(status: &'a Value) -> Option<&'a Value> {
    status["jobs"].as_array()?.iter().find(|j| j["job_type"] == "video_timeline")
}

#[test]
fn video_timeline_reports_progress_pause_retry_and_respects_policy() -> anyhow::Result<()> {
    let dir = tempdir()?;
    let media = dir.path().join("media");
    let db_path = dir.path().join("vt.sqlite");
    fs::create_dir(&media)?;
    fs::write(media.join("photo.jpg"), b"photo-bytes")?;

    let engine = Engine::open(&db_path)?;
    let lib_id = call(
        &engine,
        "library.create",
        json!({ "name": "Video Test", "db_dir": dir.path(), "initial_root_paths": [media] }),
    )["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    // Photo-only library does not synthesize a video_timeline row.
    assert!(find_video_job(&call(&engine, "jobs.status", json!({ "library_id": lib_id }))).is_none());

    let db = Connection::open(&db_path)?;
    let root_id: String = db.query_row(
        "SELECT root_id FROM watch_roots WHERE library_id = ?1 LIMIT 1",
        [&lib_id],
        |r| r.get(0),
    )?;
    for (aid, name) in [("vid-1", "a.mp4"), ("vid-2", "b.mp4"), ("vid-3", "c.mp4")] {
        db.execute(
            "INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename, imported_at, updated_at)
             VALUES (?1, ?2, 'video', ?3, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')",
            params![aid, lib_id, name],
        )?;
        db.execute(
            "INSERT INTO file_instances(file_id, asset_id, watch_root_id, rel_path, role, mime_type, byte_size, mtime_ns, quick_hash, hash_state, created_at)
             VALUES (?1, ?2, ?3, ?4, 'primary', 'video/mp4', 100, 1, ?1, 'verified', '2026-01-01T00:00:00Z')",
            params![format!("f-{aid}"), aid, root_id, name],
        )?;
    }

    let expected_job_id = format!("job-video-timeline:{lib_id}");
    let s0 = call(&engine, "jobs.status", json!({ "library_id": lib_id }));
    let v0 = find_video_job(&s0).expect("video_timeline job must be reported");
    assert_eq!(v0["job_id"], expected_job_id);
    assert_eq!(v0["status"], "queued");
    assert_eq!(v0["total_items"], 3);
    assert_eq!(v0["processed_items"], 0);
    assert_eq!(v0["failed_items"], 0);

    // 1 done -> running.
    db.execute(
        "INSERT INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
         VALUES ('vid-1', 'video_timeline', 'v1', 'done', '2026-01-02T00:00:00Z')",
        [],
    )?;
    let v1 = find_video_job(&call(&engine, "jobs.status", json!({ "library_id": lib_id }))).unwrap().clone();
    assert_eq!(v1["status"], "running");
    assert_eq!(v1["processed_items"], 1);
    assert_eq!(v1["failed_items"], 0);

    // Pause persists across Engine reopen.
    let paused = call(&engine, "jobs.toggle_pause", json!({ "job_id": expected_job_id }));
    assert_eq!(paused["status"], "paused");
    drop(engine);
    let engine = Engine::open(&db_path)?;
    assert_eq!(
        find_video_job(&call(&engine, "jobs.status", json!({ "library_id": lib_id }))).unwrap()["status"],
        "paused"
    );
    let resumed = call(&engine, "jobs.toggle_pause", json!({ "job_id": expected_job_id }));
    assert_eq!(resumed["status"], "queued");
    assert_eq!(
        find_video_job(&call(&engine, "jobs.status", json!({ "library_id": lib_id }))).unwrap()["status"],
        "running"
    );

    // 2 done + 1 failed -> completed with failed_items = 1, retry clears only failed.
    db.execute(
        "INSERT INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
         VALUES ('vid-2', 'video_timeline', 'v1', 'done', '2026-01-02T00:00:01Z'),
                ('vid-3', 'video_timeline', 'v1', 'failed', '2026-01-02T00:00:02Z')",
        [],
    )?;
    let v2 = find_video_job(&call(&engine, "jobs.status", json!({ "library_id": lib_id }))).unwrap().clone();
    assert_eq!(v2["status"], "completed");
    assert_eq!(v2["processed_items"], 2);
    assert_eq!(v2["failed_items"], 1);

    let retried = call(&engine, "jobs.retry", json!({ "job_id": expected_job_id }));
    assert_eq!(retried["status"], "queued");
    assert_eq!(retried["cleared_capabilities"], 1);
    let v3 = find_video_job(&call(&engine, "jobs.status", json!({ "library_id": lib_id }))).unwrap().clone();
    assert_eq!(v3["status"], "running");
    assert_eq!(v3["processed_items"], 2);
    assert_eq!(v3["failed_items"], 0);

    // All failed -> failed. Global pause keeps retry paused.
    db.execute_batch(
        "UPDATE analysis_capability_state SET status = 'failed' WHERE capability = 'video_timeline';
         INSERT INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
         VALUES ('vid-3', 'video_timeline', 'v1', 'failed', '2026-01-02T00:00:03Z');",
    )?;
    assert_eq!(
        find_video_job(&call(&engine, "jobs.status", json!({ "library_id": lib_id }))).unwrap()["status"],
        "failed"
    );
    call(&engine, "jobs.set_policy", json!({ "library_id": lib_id, "policy": "paused" }));
    let retry_while_paused = call(&engine, "jobs.retry", json!({ "job_id": expected_job_id }));
    assert_eq!(retry_while_paused["status"], "paused");
    call(&engine, "jobs.set_policy", json!({ "library_id": lib_id, "policy": "idle_only" }));
    assert_eq!(
        find_video_job(&call(&engine, "jobs.status", json!({ "library_id": lib_id }))).unwrap()["status"],
        "queued"
    );
    Ok(())
}

#[test]
fn library_rename_validates_persists_and_matches_library_list() -> anyhow::Result<()> {
    let dir = tempdir()?;
    let db_path = dir.path().join("rename.sqlite");
    let engine = Engine::open(&db_path)?;
    let lib_id = call(
        &engine,
        "library.create",
        json!({ "name": "Original", "db_dir": dir.path(), "initial_root_paths": [] }),
    )["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    for bad in [
        json!({ "library_id": lib_id, "name": "" }),
        json!({ "library_id": lib_id, "name": "   \t  " }),
        json!({ "library_id": lib_id, "name": "x".repeat(129) }),
        json!({ "library_id": lib_id, "name": "bad\nname" }),
        json!({ "name": "No Lib" }),
    ] {
        let err = rpc_raw(&engine, "library.rename", bad).error.expect("invalid rename must fail");
        assert_eq!(err.code, -32602);
    }
    let missing = rpc_raw(&engine, "library.rename", json!({ "library_id": "lib-missing", "name": "Ok" }))
        .error
        .expect("missing library must fail");
    assert_eq!(missing.code, -32001);

    let before_updated: String = Connection::open(&db_path)?.query_row(
        "SELECT updated_at FROM libraries WHERE library_id = ?1",
        [&lib_id],
        |r| r.get(0),
    )?;
    thread::sleep(std::time::Duration::from_millis(5));
    let renamed = call(&engine, "library.rename", json!({ "library_id": lib_id, "name": "  新图库  " }));
    assert_eq!(renamed["library_id"], lib_id);
    assert_eq!(renamed["name"], "新图库");
    assert!(renamed["updated_at"].as_str().unwrap() >= before_updated.as_str());

    drop(engine);
    let engine = Engine::open(&db_path)?;
    let list = call(&engine, "library.list", json!({}));
    assert_eq!(list["libraries"][0]["name"], "新图库");
    Ok(())
}

#[test]
fn jobs_prioritize_reorders_queue_persists_handles_empty_and_concurrency() -> anyhow::Result<()> {
    let dir = tempdir()?;
    let media = dir.path().join("media");
    let db_path = dir.path().join("prio.sqlite");
    fs::create_dir(&media)?;
    fs::write(media.join("small.jpg"), vec![1u8; 16])?;
    fs::write(media.join("medium.jpg"), vec![2u8; 128])?;
    fs::write(media.join("big.jpg"), vec![3u8; 1024])?;

    let engine = Engine::open(&db_path)?;
    let lib_id = call(
        &engine,
        "library.create",
        json!({ "name": "Prio Test", "db_dir": dir.path(), "initial_root_paths": [media] }),
    )["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    assert_eq!(rpc_raw(&engine, "jobs.prioritize", json!({ "library_id": lib_id })).error.unwrap().code, -32602);
    assert_eq!(
        rpc_raw(&engine, "jobs.prioritize", json!({ "album_id": "album-missing" })).error.unwrap().code,
        -32003
    );

    let items = call(&engine, "assets.list", json!({ "library_id": lib_id, "limit": 10 }))["items"]
        .as_array()
        .unwrap()
        .clone();
    let id_of = |name: &str| {
        items
            .iter()
            .find(|a| a["primary_filename"] == name)
            .unwrap()["asset_id"]
            .as_str()
            .unwrap()
            .to_string()
    };
    let small_id = id_of("small.jpg");
    let medium_id = id_of("medium.jpg");
    let big_id = id_of("big.jpg");

    // Prioritize largest file via asset_ids, reopen DB, verify it hashes before small.jpg.
    let p_big = call(&engine, "jobs.prioritize", json!({ "library_id": lib_id, "asset_ids": [big_id] }));
    assert_eq!(p_big["prioritized_count"], 1);
    drop(engine);
    let engine = Engine::open(&db_path)?;
    assert_eq!(engine.run_hash_batch(&lib_id, 1)?, 1);

    let db = Connection::open(&db_path)?;
    let hashed_after_one: Vec<String> = db
        .prepare("SELECT rel_path FROM file_instances WHERE hash_state = 'verified'")?
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    assert_eq!(hashed_after_one, vec!["big.jpg"]);

    // Prioritize medium.jpg via album_id.
    let album_id = call(&engine, "albums.create", json!({ "library_id": lib_id, "title": "Urgent" }))["album_id"]
        .as_str()
        .unwrap()
        .to_string();
    call(&engine, "albums.add_assets", json!({ "album_id": album_id, "asset_ids": [medium_id] }));
    let p_album = call(&engine, "jobs.prioritize", json!({ "album_id": album_id }));
    assert_eq!(p_album["prioritized_count"], 1);
    assert_eq!(engine.run_hash_batch(&lib_id, 1)?, 1);
    let hashed_after_two: Vec<String> = db
        .prepare("SELECT rel_path FROM file_instances WHERE hash_state = 'verified' ORDER BY rel_path")?
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    assert_eq!(hashed_after_two, vec!["big.jpg", "medium.jpg"]);

    // Concurrent prioritize calls stay consistent.
    let e1 = engine.clone();
    let e2 = engine.clone();
    let (l1, l2) = (lib_id.clone(), lib_id.clone());
    let (s1, m2) = (small_id.clone(), medium_id.clone());
    let h1 = thread::spawn(move || call(&e1, "jobs.prioritize", json!({ "library_id": l1, "asset_ids": [s1] })));
    let h2 = thread::spawn(move || call(&e2, "jobs.prioritize", json!({ "library_id": l2, "asset_ids": [m2] })));
    h1.join().unwrap();
    h2.join().unwrap();

    // When no work remains, prioritize returns 0 deterministically.
    assert_eq!(engine.run_hash_batch(&lib_id, 1)?, 1);
    db.execute_batch(
        "UPDATE logical_assets SET thumb_rel_path = 'thumb.jpg';
         INSERT OR REPLACE INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
         SELECT asset_id, 'core_vision', 'v2', 'done', '2026-01-03T00:00:00Z' FROM logical_assets;",
    )?;
    if cfg!(target_os = "macos") {
        db.execute(
            "INSERT OR REPLACE INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
             SELECT asset_id, 'siglip2', ?1, 'done', '2026-01-03T00:00:00Z' FROM logical_assets",
            [potags_core::siglip2::SIGLIP2_MODEL_NAME],
        )?;
    }
    let empty = call(&engine, "jobs.prioritize", json!({ "library_id": lib_id, "asset_ids": [small_id] }));
    assert_eq!(empty["prioritized_count"], 0);
    assert_eq!(empty["queue_size"], 0);
    Ok(())
}
