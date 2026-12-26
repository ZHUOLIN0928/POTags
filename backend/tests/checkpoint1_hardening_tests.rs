use potags_core::{
    models::*,
    rpc::{dispatch, Request},
    Engine,
};
use rusqlite::{params, Connection};
use serde_json::json;
use std::fs;
use tempfile::tempdir;

#[test]
fn vault_isolation_enforced_across_merge_and_export() {
    let dir = tempdir().unwrap();
    let media_a = dir.path().join("media_a");
    let media_b = dir.path().join("media_b");
    fs::create_dir_all(&media_a).unwrap();
    fs::create_dir_all(&media_b).unwrap();
    let identical_bytes = b"shared-photo-bytes-for-dedup-vault-test";
    fs::write(media_a.join("shared.jpg"), identical_bytes).unwrap();
    fs::write(media_b.join("shared.jpg"), identical_bytes).unwrap();

    let db_a_path = dir.path().join("a.sqlite");
    let db_b_path = dir.path().join("b.sqlite");
    let eng_a = Engine::open(&db_a_path).unwrap();
    let eng_b = Engine::open(&db_b_path).unwrap();

    let lib_a = eng_a
        .library_create(LibraryCreateParams {
            name: "Main".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![media_a.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();
    let lib_b = eng_b
        .library_create(LibraryCreateParams {
            name: "PrivateSrc".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![media_b.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    eng_a.run_hash_batch(&lib_a, 10).unwrap();
    eng_b.run_hash_batch(&lib_b, 10).unwrap();

    // Mark source asset as encrypted_vault in B
    let conn_b = Connection::open(&db_b_path).unwrap();
    conn_b
        .execute("UPDATE logical_assets SET vault_state = 'encrypted_vault'", [])
        .unwrap();
    drop(conn_b);

    // Merge B into A -> vaulted source assets MUST be skipped (A's plaintext stays intact)
    let merged = eng_a
        .merge(LibraryMergeParams {
            target_library_id: lib_a.clone(),
            source_library_db_path: db_b_path.to_string_lossy().into(),
        })
        .unwrap();
    assert_eq!(merged["deduped_assets"], 0);
    assert_eq!(merged["imported_assets"], 0);

    let conn_a = Connection::open(&db_a_path).unwrap();
    let (asset_id, vault_state): (String, String) = conn_a
        .query_row(
            "SELECT asset_id, vault_state FROM logical_assets LIMIT 1",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(vault_state, "none");

    // Directly mark A's asset as encrypted_vault in A's DB -> export MUST fail with VAULT_LOCKED (-32004)
    conn_a
        .execute("UPDATE logical_assets SET vault_state = 'encrypted_vault'", [])
        .unwrap();
    drop(conn_a);

    // Export of vaulted asset MUST fail with VAULT_LOCKED (-32004)
    let resp = dispatch(
        &eng_a,
        Request {
            jsonrpc: Some("2.0".into()),
            id: json!(1),
            method: "export.create".into(),
            params: json!({
                "library_id": lib_a,
                "asset_ids": [asset_id],
                "mode": "files_only",
                "target_path": dir.path().join("out").to_string_lossy()
            }),
        },
    );
    assert_eq!(resp.error.unwrap().code, -32004);

    // MCP must not see the upgraded vaulted asset
    let mcp = Engine::open_for_mcp(&db_a_path).unwrap();
    let found = mcp
        .search(SearchQueryParams {
            library_id: lib_a,
            query: "shared".into(),
            filters: None,
            limit: 10,
        })
        .unwrap();
    assert_eq!(found["total_matched"], 0);
}

#[test]
fn contract_error_codes_for_missing_dirs_libraries_and_assets() {
    let dir = tempdir().unwrap();
    let engine = Engine::memory().unwrap();
    let lib = engine
        .library_create(LibraryCreateParams {
            name: "ErrTest".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    // Nonexistent mount root -> -32002 ROOT_OFFLINE
    let mount_err = dispatch(
        &engine,
        Request {
            jsonrpc: Some("2.0".into()),
            id: json!(1),
            method: "library.mount_root".into(),
            params: json!({
                "library_id": lib,
                "abs_path": dir.path().join("does-not-exist").to_string_lossy()
            }),
        },
    );
    assert_eq!(mount_err.error.unwrap().code, -32002);

    // Invalid library_id -> -32001 LIBRARY_NOT_FOUND across query endpoints
    for (method, params) in [
        ("assets.list", json!({"library_id": "lib-missing", "limit": 10})),
        ("search.query", json!({"library_id": "lib-missing", "query": "test", "limit": 10})),
        ("albums.list", json!({"library_id": "lib-missing"})),
        ("jobs.status", json!({"library_id": "lib-missing"})),
        ("jobs.set_policy", json!({"library_id": "lib-missing", "policy": "paused"})),
    ] {
        let resp = dispatch(
            &engine,
            Request {
                jsonrpc: Some("2.0".into()),
                id: json!(2),
                method: method.into(),
                params,
            },
        );
        assert_eq!(resp.error.unwrap().code, -32001, "method {method}");
    }

    // upsert_signal missing asset -> -32003 ASSET_NOT_FOUND
    let sig_err = dispatch(
        &engine,
        Request {
            jsonrpc: Some("2.0".into()),
            id: json!(3),
            method: "assets.upsert_signal".into(),
            params: json!({
                "asset_id": "asset-missing",
                "signal_type": "ocr_text",
                "extractor_name": "apple_vision",
                "extractor_version": "1",
                "text_summary": "hello",
                "payload_json": {}
            }),
        },
    );
    assert_eq!(sig_err.error.unwrap().code, -32003);
}

#[test]
fn import_remap_same_db_collision_and_lossless_unmerge() {
    let dir = tempdir().unwrap();
    let media_a = dir.path().join("a");
    let media_b = dir.path().join("b");
    fs::create_dir_all(&media_a).unwrap();
    fs::create_dir_all(&media_b).unwrap();
    fs::write(media_a.join("common.jpg"), b"same-content-12345").unwrap();
    fs::write(media_b.join("common.jpg"), b"same-content-12345").unwrap();
    fs::write(media_b.join("only_b.jpg"), b"unique-b-content-999").unwrap();

    let db_a = dir.path().join("a.sqlite");
    let db_b = dir.path().join("b.sqlite");
    let eng_a = Engine::open(&db_a).unwrap();
    let eng_b = Engine::open(&db_b).unwrap();

    let lib_a = eng_a
        .library_create(LibraryCreateParams {
            name: "A".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![media_a.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();
    let lib_b = eng_b
        .library_create(LibraryCreateParams {
            name: "B".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![media_b.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    eng_a.run_hash_batch(&lib_a, 10).unwrap();
    eng_b.run_hash_batch(&lib_b, 10).unwrap();

    // Merge B into A, then unmerge with export_detached_db_path -> BOTH common.jpg & only_b.jpg preserved!
    let merged = eng_a
        .merge(LibraryMergeParams {
            target_library_id: lib_a.clone(),
            source_library_db_path: db_b.to_string_lossy().into(),
        })
        .unwrap();
    assert_eq!(merged["deduped_assets"], 1);
    assert_eq!(merged["imported_assets"], 1);

    let detached_db = dir.path().join("detached.sqlite");
    eng_a
        .unmerge(LibraryUnmergeParams {
            target_library_id: lib_a.clone(),
            attached_library_id: lib_b.clone(),
            export_detached_db_path: Some(detached_db.to_string_lossy().into()),
        })
        .unwrap();

    let conn_det = Connection::open(&detached_db).unwrap();
    let detached_total: i64 = conn_det
        .query_row("SELECT COUNT(*) FROM logical_assets", [], |r| r.get(0))
        .unwrap();
    assert_eq!(detached_total, 2, "detached DB must preserve deduplicated asset too");

    let conn_a = Connection::open(&db_a).unwrap();
    let orphan_aliases: i64 = conn_a
        .query_row(
            "SELECT COUNT(*) FROM asset_id_aliases WHERE reason = 'library_merge_dedup'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(orphan_aliases, 0);

    // Export index & import_remap into the SAME DB (forcing asset_id collision)
    let pkg = dir.path().join("idx.json");
    eng_a
        .export_index(LibraryExportIndexParams {
            library_id: lib_a.clone(),
            output_path: pkg.to_string_lossy().into(),
            include_thumbnails: false,
        })
        .unwrap();
    let remapped = eng_a
        .import_remap(LibraryImportRemapParams {
            package_path: pkg.to_string_lossy().into(),
            target_root_paths: vec![media_a.to_string_lossy().into()],
            auto_link_untracked: false,
        })
        .unwrap();
    assert_eq!(remapped["remapped_files"], 1);
    let new_lib = remapped["library_id"].as_str().unwrap().to_string();
    assert_ne!(new_lib, lib_a);

    // Check zero duplicate FTS rows per asset_id
    let dup_fts: i64 = conn_a
        .query_row(
            "SELECT COUNT(*) FROM (SELECT asset_id FROM fts_asset_search GROUP BY asset_id HAVING COUNT(*) > 1)",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(dup_fts, 0);
}

#[test]
fn multi_root_export_collision_direct_file_archive_and_metadata_roundtrip() {
    let dir = tempdir().unwrap();
    let root1 = dir.path().join("r1");
    let root2 = dir.path().join("r2");
    fs::create_dir_all(&root1).unwrap();
    fs::create_dir_all(&root2).unwrap();
    fs::write(root1.join("IMG_0001.jpg"), b"camera-one-jpeg-bytes").unwrap();
    fs::write(root2.join("IMG_0001.jpg"), b"camera-two-jpeg-bytes-longer").unwrap();

    let db_path = dir.path().join("main.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib = engine
        .library_create(LibraryCreateParams {
            name: "MultiRoot".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![
                root1.to_string_lossy().into(),
                root2.to_string_lossy().into(),
            ],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    let listed = engine
        .assets_list(AssetsListParams {
            library_id: lib.clone(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 10,
        })
        .unwrap();
    let ids: Vec<String> = listed["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|i| i["asset_id"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(ids.len(), 2);

    // Seed width/height/lens_model on first asset
    let conn = Connection::open(&db_path).unwrap();
    conn.execute(
        "UPDATE logical_assets SET width = 4032, height = 3024, lens_model = 'iPhone 17 Main' WHERE asset_id = ?1",
        [&ids[0]],
    )
    .unwrap();

    // Encrypted archive directly to file path (.potagsenc)
    let archive_file = dir.path().join("my-backup.potagsenc");
    engine
        .export_create(ExportCreateParams {
            library_id: lib,
            asset_ids: ids,
            mode: "encrypted_archive".into(),
            target_path: archive_file.to_string_lossy().into(),
            passphrase_ref: Some("super-secret-pass".into()),
        })
        .unwrap();
    assert!(archive_file.is_file(), "must write directly to .potagsenc file path");

    // Restore into a fresh DB
    let restore_db = dir.path().join("restored.sqlite");
    let restore_engine = Engine::open(&restore_db).unwrap();
    let restore_dir = dir.path().join("unpacked");
    let restored = restore_engine
        .restore(RestoreParams {
            archive_path: archive_file.to_string_lossy().into(),
            restore_dir: restore_dir.to_string_lossy().into(),
            passphrase_ref: "super-secret-pass".into(),
        })
        .unwrap();
    let restored_lib = restored["restored_library_id"].as_str().unwrap().to_string();

    let restored_list = restore_engine
        .assets_list(AssetsListParams {
            library_id: restored_lib.clone(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 10,
        })
        .unwrap();
    assert_eq!(restored_list["total_count"], 2, "both colliding IMG_0001.jpg must be restored");
    let has_dims = restored_list["items"]
        .as_array()
        .unwrap()
        .iter()
        .any(|i| i["width"] == 4032 && i["height"] == 3024);
    assert!(has_dims, "width & height must roundtrip through encrypted restore");

    // Verify thumbnail_gen job queued on restored library
    let jobs = restore_engine
        .jobs_status(JobsParams {
            library_id: restored_lib,
        })
        .unwrap();
    assert!(jobs["jobs"]
        .as_array()
        .unwrap()
        .iter()
        .any(|j| j["job_type"] == "thumbnail_gen" && j["status"] == "queued"));
}

#[test]
fn scheduler_completes_mixed_stub_video_vault_and_cross_column_fts_works() {
    let dir = tempdir().unwrap();
    let media = dir.path().join("media");
    fs::create_dir_all(&media).unwrap();
    // Undecodable stub photo + video file
    fs::write(media.join("corrupt.jpg"), b"not-a-valid-jpeg").unwrap();
    fs::write(media.join("clip.mov"), b"fake-video-bytes").unwrap();

    let db_path = dir.path().join("sched.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib = engine
        .library_create(LibraryCreateParams {
            name: "Sched".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    // Seed EXIF-colon captured_at + location + OCR for cross-column & date filter check
    let listed = engine
        .assets_list(AssetsListParams {
            library_id: lib.clone(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 10,
        })
        .unwrap();
    let jpg_id = listed["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|i| i["primary_filename"] == "corrupt.jpg")
        .unwrap()["asset_id"]
        .as_str()
        .unwrap()
        .to_string();
    {
        let conn = Connection::open(&db_path).unwrap();
        conn.execute(
            "UPDATE logical_assets SET captured_at = '2026:08:18 17:27:25', location_label = '上海徐汇' WHERE asset_id = ?1",
            [&jpg_id],
        )
        .unwrap();
        conn.execute(
            "UPDATE fts_asset_search SET location_label = ?1 WHERE asset_id = ?2",
            params![potags_core::text_index::tokenize("上海徐汇"), jpg_id],
        )
        .unwrap();
    }
    engine
        .upsert_signal(json!({
            "asset_id": jpg_id,
            "signal_type": "ocr_text",
            "extractor_name": "apple_vision",
            "extractor_version": "1",
            "text_summary": "精品手冲咖啡",
            "payload_json": {}
        }))
        .unwrap();

    // Cross-column multi-word Chinese search + legacy EXIF colon date filter
    let hit = engine
        .search(SearchQueryParams {
            library_id: lib.clone(),
            query: "上海 咖啡".into(),
            filters: Some(SearchFilters {
                ai_provenance_kind: None,
                media_kind: None,
                has_ocr: Some(true),
                date_from: Some("2026-08-01".into()),
                date_to: Some("2026-08-31".into()),
            }),
            limit: 10,
        })
        .unwrap();
    assert_eq!(hit["total_matched"], 1);

    // All runnable jobs must complete cleanly without infinite thumbnail retries.
    for _ in 0..5 {
        engine.run_scheduler_once().unwrap();
    }
    let jobs = engine
        .jobs_status(JobsParams {
            library_id: lib.clone(),
        })
        .unwrap();
    let jobs = jobs["jobs"].as_array().unwrap();
    for kind in ["blake3_hash", "thumbnail_gen", "ocr_extract", "ai_provenance"] {
        assert!(jobs.iter().any(|job| job["job_type"] == kind), "missing {kind}");
    }
    for job in jobs {
        // Without the Apple analysis worker, there are no capability records.
        // jobs.status must not report the scheduler's bookkeeping as real OCR.
        #[cfg(not(target_os = "macos"))]
        if matches!(job["job_type"].as_str(), Some("ocr_extract" | "ai_provenance")) {
            assert_eq!(job["status"], "queued");
            assert_eq!(job["processed_items"], 0);
            assert_eq!(job["total_items"], 2);
            continue;
        }
        // Undecodable stub video ("fake-video-bytes") must settle terminally into "failed"
        // without stalling in "queued"/"running" or triggering an infinite retry loop.
        if job["job_type"].as_str() == Some("video_timeline") {
            #[cfg(target_os = "macos")]
            {
                assert_eq!(job["status"], "failed");
                assert_eq!(job["total_items"], 1);
                assert_eq!(job["failed_items"], 1);
            }
            continue;
        }
        assert_eq!(
            job["status"], "completed",
            "job {} must finish cleanly, got {}",
            job["job_type"], job["status"]
        );
    }
    // Next tick should process 0 items (no infinite retry loop)
    assert_eq!(engine.run_scheduler_once().unwrap(), 0);
}
