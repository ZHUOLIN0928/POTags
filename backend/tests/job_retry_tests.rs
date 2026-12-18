use potags_core::{rpc, siglip2::SIGLIP2_MODEL_NAME, Engine};
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::{fs, path::Path};
use tempfile::tempdir;

fn call(engine: &Engine, method: &str, params: Value) -> Value {
    let req = json!({"jsonrpc":"2.0", "id":91, "method":method, "params":params});
    let reply = rpc::dispatch_line(engine, &req.to_string());
    assert!(reply.error.is_none(), "{method}: {:?}", reply.error);
    reply.result.unwrap()
}

fn create(engine: &Engine, root: &Path) -> Value {
    call(
        engine,
        "library.create",
        json!({
            "name":"Retry", "db_dir":root.parent().unwrap(), "initial_root_paths":[root]
        }),
    )
}

fn job(db: &Connection, lib: &str, kind: &str) -> String {
    db.query_row(
        "SELECT job_id FROM background_jobs WHERE library_id=?1 AND job_type=?2",
        params![lib, kind],
        |r| r.get(0),
    )
    .unwrap()
}

#[test]
fn retry_and_reanalysis_respect_global_pause_after_reopening() -> anyhow::Result<()> {
    let dir = tempdir()?;
    let media = dir.path().join("media");
    let path = dir.path().join("db.sqlite");
    fs::create_dir(&media)?;
    fs::write(media.join("a.jpg"), b"synthetic-a")?;
    let engine = Engine::open(&path)?;
    let created = create(&engine, &media);
    let lib = created["library_id"].as_str().unwrap();
    let db = Connection::open(&path)?;
    let hash = job(&db, lib, "blake3_hash");
    let thumb = job(&db, lib, "thumbnail_gen");
    call(
        &engine,
        "jobs.set_policy",
        json!({"library_id":lib,"policy":"paused"}),
    );
    db.execute("UPDATE background_jobs SET status='failed', failed_items=1, error_message='offline' WHERE job_id=?1", [&hash])?;
    db.execute("UPDATE file_instances SET hash_state='missing'", [])?;
    let retry = call(&engine, "jobs.retry", json!({"job_id":hash}));
    assert_eq!(retry["status"], "paused");
    assert_eq!(retry["job_id"], hash);
    let mut stmt = db.prepare(
        "SELECT status, failed_items, error_message FROM background_jobs WHERE job_id=?1",
    )?;
    let target: (String, i64, Option<String>) =
        stmt.query_row([&hash], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
    assert_eq!(target, ("paused".into(), 0, None));
    let reanalyze = call(
        &engine,
        "jobs.reanalyze",
        json!({"library_id":lib,"job_type":"thumbnail_gen","force_all":false}),
    );
    assert_eq!(reanalyze["status"], "paused");
    assert_eq!(reanalyze["job_id"], thumb);
    assert_eq!(db.query_row("SELECT COUNT(*) FROM background_jobs WHERE job_type!='quick_scan' AND status!='paused'", [], |r| r.get::<_,i64>(0))?, 0);
    drop(engine);
    let reopened = Engine::open(&path)?;
    assert_eq!(
        call(&reopened, "jobs.status", json!({"library_id":lib}))["global_policy"],
        "paused"
    );
    assert_eq!(reopened.run_scheduler_once()?, 0);
    let hash_state = || {
        db.query_row("SELECT hash_state FROM file_instances", [], |r| {
            r.get::<_, String>(0)
        })
    };
    assert_eq!(hash_state()?, "pending");
    call(
        &reopened,
        "jobs.set_policy",
        json!({"library_id":lib,"policy":"immediate"}),
    );
    reopened.run_scheduler_once()?;
    assert_eq!(hash_state()?, "verified");
    assert_eq!(fs::read(media.join("a.jpg"))?, b"synthetic-a");
    Ok(())
}

#[test]
fn retry_video_embeddings_only_requeues_missing_or_failed_index_entries() -> anyhow::Result<()> {
    let dir = tempdir()?;
    let media = dir.path().join("media");
    let path = dir.path().join("db.sqlite");
    fs::create_dir(&media)?;
    for name in [
        "ok.mp4",
        "missing.mp4",
        "failed.mp4",
        "offline.mp4",
        "private.mp4",
        "deleted.mp4",
    ] {
        fs::write(media.join(name), name.as_bytes())?;
    }
    let engine = Engine::open(&path)?;
    let created = create(&engine, &media);
    let lib = created["library_id"].as_str().unwrap();
    let db = Connection::open(&path)?;
    db.execute_batch(
        "UPDATE logical_assets SET vault_state='encrypted_vault' WHERE primary_filename='private.mp4';
         UPDATE logical_assets SET is_deleted=1 WHERE primary_filename='deleted.mp4';
         INSERT INTO analysis_capability_state(asset_id,capability,model_version,status,updated_at)
         SELECT asset_id,'video_timeline','v1','done',updated_at FROM logical_assets;"
    )?;
    db.execute("INSERT INTO analysis_capability_state(asset_id,capability,model_version,status,updated_at)
        SELECT asset_id,'video_siglip2',?1,CASE WHEN primary_filename IN ('ok.mp4','missing.mp4') THEN 'done' ELSE 'failed' END,updated_at
        FROM logical_assets", [SIGLIP2_MODEL_NAME])?;
    db.execute("INSERT INTO analysis_semantic_vectors(asset_id,library_id,model_name,dim,vector_blob,updated_at)
        SELECT asset_id,origin_library_id,CASE WHEN primary_filename='ok.mp4' THEN ?1 ELSE 'old-model' END,1,zeroblob(4),updated_at
        FROM logical_assets WHERE primary_filename IN ('ok.mp4','missing.mp4')", [SIGLIP2_MODEL_NAME])?;
    let other_media = dir.path().join("other");
    fs::create_dir(&other_media)?;
    fs::write(other_media.join("other.mp4"), b"synthetic-other")?;
    let other = create(&engine, &other_media);
    db.execute("INSERT INTO analysis_capability_state(asset_id,capability,model_version,status,updated_at)
        SELECT asset_id,'video_siglip2',?1,'failed',updated_at FROM logical_assets WHERE origin_library_id=?2",
        params![SIGLIP2_MODEL_NAME, other["library_id"].as_str().unwrap()])?;
    // Simulate a disconnected root in this library, without touching its original.
    db.execute("INSERT INTO watch_roots(root_id,library_id,display_name,abs_path,is_online,auto_ingest_new,created_at)
        VALUES('offline', ?1, 'offline','/synthetic-volume',0,0,'now')",[lib])?;
    db.execute(
        "UPDATE file_instances SET watch_root_id='offline' WHERE rel_path='offline.mp4'",
        [],
    )?;
    let thumb = job(&db, lib, "thumbnail_gen");
    call(&engine, "jobs.toggle_pause", json!({"job_id":thumb}));
    let add = call(
        &engine,
        "jobs.reanalyze",
        json!({"library_id":lib,"job_type":"semantic_embed","force_all":false}),
    );
    assert_eq!(add["status"], "queued");
    assert_eq!(add["cleared_capabilities"], 2);
    assert_eq!(add["job_id"], job(&db, lib, "semantic_embed"));
    let kept = db.prepare("SELECT primary_filename FROM logical_assets JOIN analysis_capability_state USING(asset_id)
        WHERE capability='video_siglip2' ORDER BY primary_filename")?.query_map([], |r|r.get::<_,String>(0))?.collect::<rusqlite::Result<Vec<_>>>()?;
    assert_eq!(
        kept,
        [
            "deleted.mp4",
            "offline.mp4",
            "ok.mp4",
            "other.mp4",
            "private.mp4"
        ]
    );
    assert_eq!(
        db.query_row(
            "SELECT count(*) FROM analysis_capability_state WHERE capability='video_timeline'",
            [],
            |r| r.get::<_, i64>(0)
        )?,
        6
    );
    let again = call(&engine, "jobs.retry", json!({"job_id":add["job_id"]}));
    assert_eq!(again["cleared_capabilities"], 0);
    assert_eq!(again["job_id"], add["job_id"]);
    assert_eq!(
        db.query_row(
            "SELECT status FROM background_jobs WHERE job_id=?1",
            [&thumb],
            |r| r.get::<_, String>(0)
        )?,
        "paused"
    );
    Ok(())
}

#[test]
fn failed_requeue_rolls_back_invalidated_work() -> anyhow::Result<()> {
    let dir = tempdir()?;
    let media = dir.path().join("media");
    let path = dir.path().join("db.sqlite");
    fs::create_dir(&media)?;
    fs::write(media.join("a.jpg"), b"read-only source")?;
    let engine = Engine::open(&path)?;
    let created = create(&engine, &media);
    let lib = created["library_id"].as_str().unwrap();
    let db = Connection::open(&path)?;
    let id = job(&db, lib, "thumbnail_gen");
    db.execute_batch(
        "UPDATE logical_assets SET thumb_rel_path='keep.webp';
         CREATE TRIGGER fail_requeue BEFORE UPDATE ON background_jobs
         WHEN NEW.job_type='thumbnail_gen'
         BEGIN SELECT RAISE(ABORT,'simulated interruption'); END;",
    )?;
    let req = json!({"jsonrpc":"2.0","id":9,"method":"jobs.retry","params":{"job_id":id,"force_all":true}});
    assert!(rpc::dispatch_line(&engine, &req.to_string())
        .error
        .is_some());
    assert_eq!(
        db.query_row("SELECT thumb_rel_path FROM logical_assets", [], |row| {
            row.get::<_, String>(0)
        })?,
        "keep.webp"
    );
    Ok(())
}

#[test]
fn force_reanalysis_only_wakes_needed_hash_work_in_its_library() -> anyhow::Result<()> {
    for kind in ["semantic_embed", "ocr_extract", "ai_provenance", "all"] {
        for preverified in [false, true] {
            let dir = tempdir()?;
            let media = dir.path().join("first");
            let other_media = dir.path().join("second");
            fs::create_dir(&media)?;
            fs::create_dir(&other_media)?;
            fs::write(media.join("a.jpg"), b"synthetic-a")?;
            fs::write(other_media.join("b.jpg"), b"synthetic-b")?;
            let path = dir.path().join("jobs.sqlite");
            let engine = Engine::open(&path)?;
            let created = create(&engine, &media);
            let other = create(&engine, &other_media);
            let lib = created["library_id"].as_str().unwrap();
            let other_lib = other["library_id"].as_str().unwrap();
            let db = Connection::open(&path)?;
            if preverified {
                // Use the real hash step, not an artificial status edit.
                assert_eq!(engine.run_hash_batch(lib, 8)?, 1);
            }
            let hash = job(&db, lib, "blake3_hash");
            let other_hash = job(&db, other_lib, "blake3_hash");
            let thumb = job(&db, lib, "thumbnail_gen");
            for id in [lib, other_lib] {
                call(&engine, "jobs.set_policy", json!({"library_id":id,"policy":"paused"}));
            }
            let job_status = |id: &str| -> rusqlite::Result<String> {
                db.query_row("SELECT status FROM background_jobs WHERE job_id=?1", [id], |r| r.get(0))
            };
            let file_hash_state = |rel: &str| -> rusqlite::Result<String> {
                db.query_row("SELECT hash_state FROM file_instances WHERE rel_path=?1", [rel], |r| r.get(0))
            };
            assert_eq!(job_status(&hash)?, "paused");
            assert_eq!(file_hash_state("a.jpg")?, if preverified { "verified" } else { "pending" });
            let result = call(
                &engine,
                "jobs.reanalyze",
                json!({"library_id":lib,"job_type":kind,"force_all":true}),
            );
            assert_eq!(result["status"], "queued");
            assert_eq!(job_status(&hash)?, if preverified { "paused" } else { "queued" });
            assert_eq!(job_status(&other_hash)?, "paused");
            assert_eq!(job_status(&thumb)?, "paused");
            for _ in 0..3 {
                engine.run_scheduler_once()?;
            }
            assert_eq!(file_hash_state("a.jpg")?, "verified");
            assert_eq!(file_hash_state("b.jpg")?, "pending");
            assert_eq!(job_status(&thumb)?, "paused");
            assert_eq!(fs::read(media.join("a.jpg"))?, b"synthetic-a");
            assert_eq!(fs::read(other_media.join("b.jpg"))?, b"synthetic-b");
        }
    }
    Ok(())
}
