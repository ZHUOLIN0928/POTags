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

#[test]
fn assets_list_and_people_assets_include_primary_abs_path() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("AbsPathRoot");
    fs::create_dir_all(&root).unwrap();
    let file_path = root.join("hello.jpg");
    fs::write(&file_path, b"hello").unwrap();

    let db_path = tmp.path().join("potags.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let created = rpc(
        &engine,
        "library.create",
        json!({ "name": "绝对路径测试", "db_dir": tmp.path(), "initial_root_paths": [root] }),
    );
    let lib_id = created["library_id"].as_str().unwrap().to_string();

    let listed = rpc(&engine, "assets.list", json!({ "library_id": lib_id, "limit": 10 }));
    let item = &listed["items"][0];
    let asset_id = item["asset_id"].as_str().unwrap().to_string();
    let expected = file_path.to_string_lossy().to_string();
    assert_eq!(item["primary_abs_path"].as_str(), Some(expected.as_str()));

    let conn = Connection::open(&db_path).unwrap();
    conn.execute(
        "INSERT INTO analysis_face_identities(identity_id, library_id, display_name, embedding_json, sample_count, user_labeled, created_at, updated_at)
         VALUES('p-abs', ?1, '张三', '[0.1]', 1, 1, '2026-12-19', '2026-12-19')",
        [&lib_id],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO analysis_face_observations(asset_id, face_ordinal, library_id, identity_id, embedding_json, bbox_json, confidence, created_at)
         VALUES(?1, 0, ?2, 'p-abs', '[0.1]', '{\"x\":0,\"y\":0,\"width\":0.2,\"height\":0.2}', 0.9, '2026-12-19')",
        params![asset_id, lib_id],
    )
    .unwrap();

    let passets = rpc(
        &engine,
        "people.assets",
        json!({ "library_id": lib_id, "person_id": "p-abs", "limit": 10 }),
    );
    assert_eq!(passets["items"][0]["primary_abs_path"].as_str(), Some(expected.as_str()));
}

#[test]
fn jobs_reanalyze_face_cluster_maps_to_ocr_extract_without_check_failure() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("Reanalyze");
    fs::create_dir_all(&root).unwrap();
    fs::write(root.join("p.jpg"), b"img").unwrap();

    let db_path = tmp.path().join("potags.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let created = rpc(
        &engine,
        "library.create",
        json!({ "name": "重算映射测试", "db_dir": tmp.path(), "initial_root_paths": [root] }),
    );
    let lib_id = created["library_id"].as_str().unwrap().to_string();
    let listed = rpc(&engine, "assets.list", json!({ "library_id": lib_id, "limit": 10 }));
    let asset_id = listed["items"][0]["asset_id"].as_str().unwrap().to_string();

    let conn = Connection::open(&db_path).unwrap();
    conn.execute(
        "INSERT INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
         VALUES(?1, 'faces_sface', '1', 'done', '2026-12-19')",
        [&asset_id],
    )
    .unwrap();
    conn.execute(
        "DELETE FROM background_jobs WHERE library_id = ?1 AND job_type = 'ocr_extract'",
        [&lib_id],
    )
    .unwrap();

    let res = rpc(
        &engine,
        "jobs.reanalyze",
        json!({ "library_id": lib_id, "job_type": "face_cluster", "force_all": true }),
    );
    assert_eq!(res["cleared_capabilities"], 1);
    assert_eq!(res["status"], "queued");
    assert_eq!(count(&conn, "analysis_capability_state WHERE capability = 'faces_sface'"), 0);
    assert_eq!(count(&conn, "background_jobs WHERE job_type = 'ocr_extract' AND status = 'queued'"), 1);
}

#[test]
fn albums_and_people_exclude_offline_assets_and_keep_smart_offline() {
    let tmp = tempdir().unwrap();
    let root_on = tmp.path().join("OnlineRoot");
    let root_off = tmp.path().join("OfflineRoot");
    fs::create_dir_all(&root_on).unwrap();
    fs::create_dir_all(&root_off).unwrap();
    fs::write(root_on.join("on.jpg"), b"online").unwrap();
    fs::write(root_off.join("off.jpg"), b"offline").unwrap();

    let db_path = tmp.path().join("potags.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let created = rpc(
        &engine,
        "library.create",
        json!({ "name": "在线隔离测试", "db_dir": tmp.path(), "initial_root_paths": [root_on, root_off] }),
    );
    let lib_id = created["library_id"].as_str().unwrap().to_string();
    let root_off_id = created["watch_root_ids"][1].as_str().unwrap().to_string();

    let listed = rpc(&engine, "assets.list", json!({ "library_id": lib_id, "limit": 10 }));
    let mut on_id = String::new();
    let mut off_id = String::new();
    for item in listed["items"].as_array().unwrap() {
        let aid = item["asset_id"].as_str().unwrap().to_string();
        if item["primary_filename"] == "on.jpg" {
            on_id = aid;
        } else {
            off_id = aid;
        }
    }

    let album = rpc(&engine, "albums.create", json!({ "library_id": lib_id, "title": "混合相簿" }));
    let album_id = album["album_id"].as_str().unwrap().to_string();
    rpc(
        &engine,
        "albums.add_assets",
        json!({ "album_id": album_id, "asset_ids": [on_id, off_id] }),
    );

    let conn = Connection::open(&db_path).unwrap();
    conn.execute("UPDATE watch_roots SET is_online = 0 WHERE root_id = ?1", [&root_off_id]).unwrap();
    conn.execute(
        "INSERT INTO analysis_face_identities(identity_id, library_id, display_name, embedding_json, sample_count, user_labeled, created_at, updated_at)
         VALUES('p-mixed', ?1, '混合人物', '[0.1]', 2, 1, '2026-12-19', '2026-12-19'),
               ('p-off', ?1, '离线人物', '[0.2]', 1, 1, '2026-12-19', '2026-12-19')",
        [&lib_id],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO analysis_face_observations(asset_id, face_ordinal, library_id, identity_id, embedding_json, bbox_json, confidence, created_at)
         VALUES(?1, 0, ?3, 'p-mixed', '[0.1]', '{}', 0.9, '2026-12-19'),
               (?2, 0, ?3, 'p-mixed', '[0.1]', '{}', 0.95, '2026-12-19'),
               (?2, 1, ?3, 'p-off', '[0.2]', '{}', 0.95, '2026-12-19')",
        params![on_id, off_id, lib_id],
    )
    .unwrap();

    let albums = rpc(&engine, "albums.list", json!({ "library_id": lib_id }));
    let smart = albums["smart_albums"].as_array().unwrap();
    assert_eq!(smart.iter().find(|a| a["album_id"] == "smart-photos").unwrap()["asset_count"], 1);
    assert_eq!(smart.iter().find(|a| a["album_id"] == "smart-offline").unwrap()["asset_count"], 1);
    let user_album = albums["user_albums"].as_array().unwrap().iter().find(|a| a["album_id"] == album_id).unwrap();
    assert_eq!(user_album["asset_count"], 1);

    let people = rpc(&engine, "people.list", json!({ "library_id": lib_id }));
    let plist = people["people"].as_array().unwrap();
    assert_eq!(plist.len(), 1);
    assert_eq!(plist[0]["person_id"], "p-mixed");
    assert_eq!(plist[0]["asset_count"], 1);
    assert_eq!(plist[0]["cover_asset_id"], on_id);

    let passets = rpc(&engine, "people.assets", json!({ "library_id": lib_id, "person_id": "p-mixed" }));
    assert_eq!(passets["total_count"], 1);
    assert_eq!(passets["items"][0]["asset_id"], on_id);
}

#[test]
fn truth_clamps_stale_totals_and_counts_failed_thumbnails() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("TruthRoot");
    fs::create_dir_all(&root).unwrap();

    let db_path = tmp.path().join("potags.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let created = rpc(
        &engine,
        "library.create",
        json!({ "name": "真值校准测试", "db_dir": tmp.path(), "initial_root_paths": [root] }),
    );
    let lib_id = created["library_id"].as_str().unwrap().to_string();

    // 在线目录但 online_total == 0 时，也不得泄漏旧的 65321
    let conn = Connection::open(&db_path).unwrap();
    conn.execute(
        "INSERT INTO background_jobs(job_id, library_id, job_type, title, status, schedule_policy, total_items, processed_items, failed_items, created_at, updated_at)
         VALUES('job-stale-1', ?1, 'thumbnail_gen', '生成缩略图', 'queued', 'idle_only', 65321, 500, 3, '2026-12-19', '2026-12-19')",
        [&lib_id],
    )
    .unwrap();
    let empty_status = rpc(&engine, "jobs.status", json!({ "library_id": lib_id }));
    let thumb_empty = empty_status["jobs"].as_array().unwrap().iter().find(|j| j["job_type"] == "thumbnail_gen").unwrap();
    assert_eq!(thumb_empty["total_items"], 0);
    assert_eq!(thumb_empty["processed_items"], 0);
    assert_eq!(thumb_empty["failed_items"], 0);

    // 写入 1 张缩略图失败（thumb_rel_path = ''）与重复的旧任务行后，验证新挂载目录触发 enqueue_or_merge_job 清理重复行且不膨胀 total_items
    let root2 = tmp.path().join("TruthRoot2");
    fs::create_dir_all(&root2).unwrap();
    fs::write(root2.join("fail.jpg"), b"fail-img").unwrap();
    conn.execute(
        "INSERT INTO background_jobs(job_id, library_id, job_type, title, status, schedule_policy, total_items, processed_items, failed_items, created_at, updated_at)
         VALUES('job-dup-old', ?1, 'thumbnail_gen', '旧重复任务', 'queued', 'idle_only', 65321, 1000, 0, '2025-01-01', '2025-01-01')",
        [&lib_id],
    )
    .unwrap();
    rpc(&engine, "library.mount_root", json!({ "library_id": lib_id, "abs_path": root2 }));
    assert_eq!(count(&conn, "background_jobs WHERE job_type = 'thumbnail_gen'"), 1);
    let (stored_total, stored_proc): (i64, i64) = conn
        .query_row(
            "SELECT total_items, processed_items FROM background_jobs WHERE job_type = 'thumbnail_gen'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!((stored_total, stored_proc), (1, 1));

    let listed = rpc(&engine, "assets.list", json!({ "library_id": lib_id, "limit": 10 }));
    let asset_id = listed["items"][0]["asset_id"].as_str().unwrap().to_string();
    conn.execute("UPDATE logical_assets SET thumb_rel_path = '' WHERE asset_id = ?1", [&asset_id]).unwrap();
    let status = rpc(&engine, "jobs.status", json!({ "library_id": lib_id }));
    let thumb = status["jobs"].as_array().unwrap().iter().find(|j| j["job_type"] == "thumbnail_gen").unwrap();
    assert_eq!(thumb["total_items"], 1);
    assert_eq!(thumb["processed_items"], 0);
    assert_eq!(thumb["failed_items"], 1);
    assert!(status.get("capability_counts").is_some());
}
