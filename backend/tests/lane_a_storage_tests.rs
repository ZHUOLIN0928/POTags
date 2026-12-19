use potags_core::{
    pipeline::{PipelineResult, PixelRect, RegionSignal},
    rpc::{dispatch, Request},
    Engine,
};
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::fs;
use tempfile::tempdir;

fn rpc(engine: &Engine, method: &str, params: Value) -> Value {
    let resp = dispatch(
        engine,
        Request {
            jsonrpc: Some("2.0".into()),
            id: json!(1),
            method: method.into(),
            params,
        },
    );
    assert!(resp.error.is_none(), "{method} failed: {:?}", resp.error);
    resp.result.unwrap()
}

fn count(conn: &Connection, sql: &str) -> i64 {
    conn.query_row(&format!("SELECT COUNT(*) FROM {sql}"), [], |r| r.get(0))
        .unwrap()
}

#[test]
fn zombie_jobs_cleaned_on_root_removal_and_readd_starts_fresh() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("SeagatePhotos");
    fs::create_dir_all(&root).unwrap();
    fs::write(root.join("a.jpg"), b"sample-photo-a").unwrap();
    fs::write(root.join("b.jpg"), b"sample-photo-b").unwrap();

    let db_path = tmp.path().join("potags.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let created = rpc(
        &engine,
        "library.create",
        json!({ "name": "外置盘测试库", "db_dir": tmp.path(), "initial_root_paths": [root] }),
    );
    let lib_id = created["library_id"].as_str().unwrap().to_string();
    let root_id = created["watch_root_ids"][0].as_str().unwrap().to_string();

    // 模拟 65321 张大库扫描期间全部后台任务处于 running 态
    let conn = Connection::open(&db_path).unwrap();
    for jtype in [
        "quick_scan",
        "blake3_hash",
        "thumbnail_gen",
        "ocr_extract",
        "ai_provenance",
        "semantic_embed",
    ] {
        let updated = conn
            .execute(
                "UPDATE background_jobs SET status = 'running', total_items = 65321, processed_items = 1234
                 WHERE library_id = ?1 AND job_type = ?2",
                params![lib_id, jtype],
            )
            .unwrap();
        if updated == 0 {
            conn.execute(
                "INSERT INTO background_jobs(job_id, library_id, job_type, title, status, schedule_policy, total_items, processed_items, failed_items, created_at, updated_at)
                 VALUES(?1, ?2, ?3, ?3, 'running', 'idle_only', 65321, 1234, 0, '2026-12-19', '2026-12-19')",
                params![format!("job-{jtype}"), lib_id, jtype],
            )
            .unwrap();
        }
    }

    let removed = rpc(
        &engine,
        "library.remove_root",
        json!({ "library_id": lib_id, "root_id": root_id }),
    );
    assert_eq!(removed["removed_assets"], 2);
    assert_eq!(count(&conn, "watch_roots"), 0);
    assert_eq!(count(&conn, "logical_assets"), 0);
    assert_eq!(count(&conn, "background_jobs WHERE status IN ('running', 'queued')"), 0);
    assert_eq!(count(&conn, "background_jobs WHERE total_items > 0"), 0);
    assert_eq!(count(&conn, "job_checkpoints"), 0);

    // 重新挂载同一目录应干净重启并重新入库 2 项资产
    let remounted = rpc(
        &engine,
        "library.mount_root",
        json!({ "library_id": lib_id, "abs_path": root }),
    );
    assert_ne!(remounted["root_id"].as_str().unwrap(), root_id);
    assert_eq!(count(&conn, "logical_assets"), 2);
    assert_eq!(count(&conn, "watch_roots"), 1);
    assert!(root.join("a.jpg").exists(), "原图文件绝不能被删除");
    assert!(root.join("b.jpg").exists(), "原图文件绝不能被删除");
}

#[test]
fn clear_index_removes_all_non_vaulted_state_and_preserves_disk_and_vault() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("Photos");
    fs::create_dir_all(&root).unwrap();
    let img_a = root.join("keep_on_disk.jpg");
    let img_b = root.join("vaulted_item.jpg");
    fs::write(&img_a, b"photo-a").unwrap();
    fs::write(&img_b, b"photo-b").unwrap();

    let db_path = tmp.path().join("potags.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let created = rpc(
        &engine,
        "library.create",
        json!({ "name": "清空索引测试", "db_dir": tmp.path(), "initial_root_paths": [root] }),
    );
    let lib_id = created["library_id"].as_str().unwrap().to_string();

    let thumbs_dir = tmp.path().join("thumbs");
    fs::create_dir_all(&thumbs_dir).unwrap();
    fs::write(thumbs_dir.join("dummy.jpg"), b"thumb").unwrap();

    let conn = Connection::open(&db_path).unwrap();
    conn.execute(
        "UPDATE logical_assets SET vault_state = 'encrypted_vault' WHERE primary_filename = 'vaulted_item.jpg'",
        [],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO analysis_face_identities(identity_id, library_id, display_name, embedding_json, sample_count, user_labeled, created_at, updated_at)
         VALUES('face-orphan', ?1, '测试人物', '[0.1,0.2]', 1, 0, '2026-12-19', '2026-12-19')",
        [&lib_id],
    )
    .unwrap();
    conn.execute(
        "UPDATE background_jobs SET status = 'running', total_items = 65321, processed_items = 10 WHERE library_id = ?1",
        [&lib_id],
    )
    .unwrap();

    let cleared = rpc(
        &engine,
        "library.clear_index",
        json!({ "library_id": lib_id }),
    );
    assert_eq!(cleared["removed_roots"], 1);
    assert_eq!(cleared["removed_assets"], 1);
    assert_eq!(count(&conn, "watch_roots"), 0);
    assert_eq!(count(&conn, "file_instances"), 0);
    assert_eq!(count(&conn, "logical_assets WHERE vault_state = 'none'"), 0);
    assert_eq!(count(&conn, "logical_assets WHERE vault_state = 'encrypted_vault'"), 1);
    assert_eq!(count(&conn, "analysis_face_identities"), 0);
    assert_eq!(count(&conn, "background_jobs WHERE status IN ('running', 'queued')"), 0);
    assert_eq!(count(&conn, "background_jobs WHERE total_items > 0"), 0);
    assert_eq!(count(&conn, "job_checkpoints"), 0);
    assert_eq!(count(&conn, "pragma_foreign_key_check"), 0);
    assert!(img_a.exists() && img_b.exists(), "清空索引绝不删除硬盘原片");
}

#[test]
fn fk_safe_pipeline_persist_skips_deleted_asset_without_error_787() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("Media");
    fs::create_dir_all(&root).unwrap();
    fs::write(root.join("gone.jpg"), b"bytes").unwrap();

    let db_path = tmp.path().join("potags.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let created = rpc(
        &engine,
        "library.create",
        json!({ "name": "FK 竞态测试", "db_dir": tmp.path(), "initial_root_paths": [root] }),
    );
    let lib_id = created["library_id"].as_str().unwrap().to_string();
    let root_id = created["watch_root_ids"][0].as_str().unwrap().to_string();
    let listed = rpc(&engine, "assets.list", json!({ "library_id": lib_id, "limit": 10 }));
    let asset_id = listed["items"][0]["asset_id"].as_str().unwrap().to_string();

    // 模拟离锁分析期间目录被移出、asset_id 已被删除
    rpc(&engine, "library.remove_root", json!({ "library_id": lib_id, "root_id": root_id }));

    let result = PipelineResult {
        source_path: root.join("gone.jpg"),
        original_width: 100,
        original_height: 100,
        detector_width: 100,
        detector_height: 100,
        regions: vec![RegionSignal {
            signal_type: "ocr_text".into(),
            label: "text".into(),
            confidence: 0.9,
            rect: PixelRect { x: 0, y: 0, width: 50, height: 50 },
            text_summary: Some("should not throw fk 787".into()),
            payload: json!({}),
        }],
        combined_payload: json!({}),
    };
    let written = engine.persist_pipeline_result(&asset_id, &result).unwrap();
    assert_eq!(written, 0);
    let conn = Connection::open(&db_path).unwrap();
    assert_eq!(count(&conn, "asset_signals"), 0);
    assert_eq!(count(&conn, "pragma_foreign_key_check"), 0);
}

#[test]
fn jobs_truth_normalizes_stale_running_jobs_when_no_online_roots() {
    let tmp = tempdir().unwrap();
    let db_path = tmp.path().join("potags.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let created = rpc(
        &engine,
        "library.create",
        json!({ "name": "空库僵尸校准", "db_dir": tmp.path(), "initial_root_paths": [] }),
    );
    let lib_id = created["library_id"].as_str().unwrap().to_string();
    let conn = Connection::open(&db_path).unwrap();
    conn.execute(
        "INSERT INTO background_jobs(job_id, library_id, job_type, title, status, schedule_policy, total_items, processed_items, failed_items, created_at, updated_at)
         VALUES('job-stale-thumb', ?1, 'thumbnail_gen', '生成缩略图', 'running', 'idle_only', 65321, 99, 3, '2026-12-19', '2026-12-19')",
        [&lib_id],
    )
    .unwrap();

    let status = rpc(&engine, "jobs.status", json!({ "library_id": lib_id }));
    let thumb = status["jobs"]
        .as_array()
        .unwrap()
        .iter()
        .find(|j| j["job_type"] == "thumbnail_gen")
        .unwrap();
    assert_eq!(thumb["status"], "paused");
    assert_eq!(thumb["total_items"], 0);
    assert_eq!(thumb["processed_items"], 0);
    assert_eq!(thumb["failed_items"], 0);
}
