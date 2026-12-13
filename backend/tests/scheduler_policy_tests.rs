use potags_core::{rpc, Engine};
use rusqlite::Connection;
use serde_json::{json, Value};
use std::fs;
use tempfile::tempdir;

fn call(engine: &Engine, method: &str, params: Value) -> Value {
    let request = json!({"jsonrpc":"2.0", "id":1, "method":method, "params":params});
    let response = rpc::dispatch(engine, serde_json::from_value(request).unwrap());
    assert!(response.error.is_none(), "{method}: {:?}", response.error);
    response.result.unwrap()
}

#[test]
fn background_tick_prioritizes_immediate_and_respects_pause_then_resume() {
    let dir = tempdir().unwrap();
    let path = dir.path().join("scheduler.sqlite");
    let engine = Engine::open(&path).unwrap();
    let db = Connection::open(&path).unwrap();
    // Observe real work order, not a separate implementation of the priority rules.
    db.execute_batch(
        "CREATE TABLE hash_log(library_id TEXT NOT NULL);
         CREATE TRIGGER log_hash AFTER UPDATE OF hash_state ON file_instances
         WHEN NEW.hash_state = 'verified'
         BEGIN
           INSERT INTO hash_log SELECT library_id FROM watch_roots WHERE root_id = NEW.watch_root_id;
         END;",
    )
    .unwrap();
    let mut libs = Vec::new();
    for index in 0..4 {
        let media = dir.path().join(format!("media-{index}"));
        fs::create_dir(&media).unwrap();
        fs::write(media.join("stub.jpg"), format!("synthetic-{index}")).unwrap();
        let result = call(
            &engine,
            "library.create",
            json!({"name":format!("test-{index}"), "db_dir":dir.path(), "initial_root_paths":[media]}),
        );
        libs.push(result["library_id"].as_str().unwrap().to_owned());
    }

    // Assign priorities opposite to lexical id order so accidental id ordering always fails.
    libs.sort();
    for (id, policy) in libs
        .iter()
        .zip(["paused", "idle_only", "auto", "immediate"])
    {
        call(
            &engine,
            "jobs.set_policy",
            json!({"library_id": id, "policy": policy}),
        );
    }
    let config = call(
        &engine,
        "jobs.set_performance",
        json!({"worker_concurrency": 100, "max_memory_mb": 0, "model_ttl_secs": 0}),
    );
    assert_eq!(config["worker_concurrency"], 8);
    assert_eq!(potags_core::model_lifecycle::configured_model_ttl(), None);
    let log = || {
        db.prepare("SELECT library_id FROM hash_log ORDER BY rowid")
            .unwrap()
            .query_map([], |row| row.get::<_, String>(0))
            .unwrap()
            .collect::<rusqlite::Result<Vec<_>>>()
            .unwrap()
    };
    let (processed, delay) = engine.run_scheduler_background_tick_adaptive().unwrap();
    assert!(processed >= 3);
    assert_eq!(delay, 10);
    let expected: Vec<_> = libs.iter().rev().cloned().collect();
    assert_eq!(log(), expected[..3]);
    let paused = call(&engine, "jobs.status", json!({"library_id": libs[0]}));
    assert_eq!(paused["global_policy"], "paused");
    engine.run_scheduler_once().unwrap();
    assert_eq!(log().len(), 3, "manual tick must also respect pause");

    call(
        &engine,
        "jobs.set_policy",
        json!({"library_id": libs[0], "policy": "immediate"}),
    );
    engine.run_scheduler_background_tick_adaptive().unwrap();
    assert_eq!(log(), expected);
}
