use potags_core::{models::*, Engine};
use rusqlite::{params, Connection};
use serde_json::Value;
use std::fs;
use tempfile::tempdir;

fn count(conn: &Connection, sql: &str) -> i64 {
    conn.query_row(sql, [], |r| r.get(0)).unwrap()
}

#[test]
fn create_and_mount_root_scans_and_enqueues_jobs() {
    let dir = tempdir().unwrap();
    let root1 = dir.path().join("root1");
    let root2 = dir.path().join("root2");
    fs::create_dir_all(&root1).unwrap();
    fs::create_dir_all(&root2).unwrap();
    fs::write(root1.join("a.jpg"), b"photo-a-bytes").unwrap();
    fs::write(root2.join("b.png"), b"photo-b-bytes").unwrap();

    let db_path = dir.path().join("main.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let created = engine
        .library_create(LibraryCreateParams {
            name: "主资源库".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![root1.to_string_lossy().into()],
        })
        .unwrap();
    let lib_id = created["library_id"].as_str().unwrap().to_string();
    assert!(lib_id.starts_with("lib-"));
    assert_eq!(created["watch_root_ids"].as_array().unwrap().len(), 1);
    assert!(created["initial_scan_job_id"].as_str().unwrap().starts_with("job-"));

    let mounted = engine
        .mount_root(LibraryMountRootParams {
            library_id: lib_id.clone(),
            abs_path: root2.to_string_lossy().into(),
            display_name: Some("外置盘目录".into()),
            auto_ingest_new: Some(true),
        })
        .unwrap();
    assert!(mounted["root_id"].as_str().unwrap().starts_with("root-"));
    assert!(mounted["scan_job_id"].as_str().unwrap().starts_with("job-"));

    let conn = Connection::open(&db_path).unwrap();
    assert_eq!(count(&conn, "SELECT count(*) FROM watch_roots"), 2);
    assert_eq!(count(&conn, "SELECT count(*) FROM logical_assets"), 2);
    assert_eq!(count(&conn, "SELECT count(*) FROM file_instances"), 2);
    assert_eq!(
        count(&conn, "SELECT count(*) FROM background_jobs WHERE job_type='quick_scan' AND status='completed'"),
        2
    );
    for kind in ["blake3_hash", "thumbnail_gen", "ai_provenance", "ocr_extract"] {
        let (rows, total): (i64, i64) = conn
            .query_row(
                "SELECT count(*), COALESCE(SUM(total_items), 0) FROM background_jobs WHERE job_type=?1 AND status='queued'",
                [kind],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(rows, 1, "expected 1 merged queued job row for {kind}");
        assert_eq!(total, 2, "expected combined total_items=2 for {kind}");
    }
}

#[test]
fn merge_dedup_and_unmerge_with_detached_export() {
    let dir = tempdir().unwrap();
    let target_media = dir.path().join("target_media");
    let source_media = dir.path().join("source_media");
    fs::create_dir_all(&target_media).unwrap();
    fs::create_dir_all(&source_media).unwrap();

    let shared_bytes = b"shared-photo-identical-payload-123456";
    let shared_b3 = blake3::hash(shared_bytes).to_hex().to_string();
    fs::write(target_media.join("shared.jpg"), shared_bytes).unwrap();
    fs::write(target_media.join("target_only.jpg"), b"target-only-payload").unwrap();
    fs::write(source_media.join("shared_copy.jpg"), shared_bytes).unwrap();
    fs::write(source_media.join("source_u1.jpg"), b"source-unique-one").unwrap();
    fs::write(source_media.join("source_u2.jpg"), b"source-unique-two").unwrap();

    let target_db = dir.path().join("target.sqlite");
    let source_db = dir.path().join("source.sqlite");
    let detached_db = dir.path().join("detached.sqlite");

    let target_engine = Engine::open(&target_db).unwrap();
    let target_lib = target_engine
        .library_create(LibraryCreateParams {
            name: "目标主库".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![target_media.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    let source_engine = Engine::open(&source_db).unwrap();
    let source_lib = source_engine
        .library_create(LibraryCreateParams {
            name: "待合并子库".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![source_media.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    // Mark target's shared.jpg as verified with full BLAKE3 hash and promote its asset_id.
    let canonical_id = format!("b3:{shared_b3}");
    {
        let conn = Connection::open(&target_db).unwrap();
        let old_id: String = conn
            .query_row(
                "SELECT asset_id FROM logical_assets WHERE primary_filename='shared.jpg'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        conn.execute("PRAGMA foreign_keys = OFF", []).unwrap();
        conn.execute(
            "UPDATE logical_assets SET asset_id=?1 WHERE asset_id=?2",
            params![canonical_id, old_id],
        )
        .unwrap();
        conn.execute(
            "UPDATE file_instances SET asset_id=?1, blake3_hash=?2, hash_state='verified' WHERE asset_id=?3",
            params![canonical_id, shared_b3, old_id],
        )
        .unwrap();
        conn.execute(
            "UPDATE fts_asset_search SET asset_id=?1 WHERE asset_id=?2",
            params![canonical_id, old_id],
        )
        .unwrap();
    }

    // In source DB, set verified blake3_hash on shared_copy.jpg (keeping a distinct temp asset_id)
    // and add an OCR signal + album referencing all 3 source assets.
    let src_shared_id: String;
    {
        let conn = Connection::open(&source_db).unwrap();
        src_shared_id = conn
            .query_row(
                "SELECT asset_id FROM logical_assets WHERE primary_filename='shared_copy.jpg'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let src_u1_id: String = conn
            .query_row(
                "SELECT asset_id FROM logical_assets WHERE primary_filename='source_u1.jpg'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let src_u2_id: String = conn
            .query_row(
                "SELECT asset_id FROM logical_assets WHERE primary_filename='source_u2.jpg'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        conn.execute(
            "UPDATE file_instances SET blake3_hash=?1, hash_state='verified' WHERE asset_id=?2",
            params![shared_b3, src_shared_id],
        )
        .unwrap();
        let now = "2026-01-01T00:00:00Z";
        conn.execute(
            "INSERT INTO asset_signals(signal_id,asset_id,signal_type,extractor_name,extractor_version,confidence,text_summary,payload_json,created_at,updated_at)
             VALUES('sig-ocr-u1',?1,'ocr_text','apple_vision_ocr','1.0',0.98,'上海徐汇发票','{\"lines\":[\"上海徐汇发票\"]}',?2,?2)",
            params![src_u1_id, now],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO albums(album_id,origin_library_id,title,album_kind,cover_asset_id,sort_order,created_at,updated_at)
             VALUES('alb-src-1',?1,'旅行相簿','user_manual',?2,0,?3,?3)",
            params![source_lib, src_u1_id, now],
        )
        .unwrap();
        for (idx, aid) in [&src_shared_id, &src_u1_id, &src_u2_id].iter().enumerate() {
            conn.execute(
                "INSERT INTO album_assets(album_id,asset_id,origin_library_id,added_at,sort_order)
                 VALUES('alb-src-1',?1,?2,?3,?4)",
                params![aid, source_lib, now, idx as i64],
            )
            .unwrap();
        }
    }

    let merged = target_engine
        .merge(LibraryMergeParams {
            target_library_id: target_lib.clone(),
            source_library_db_path: source_db.to_string_lossy().into(),
        })
        .unwrap();
    assert_eq!(merged["attached_library_id"], source_lib);
    assert_eq!(merged["imported_assets"], 2);
    assert_eq!(merged["deduped_assets"], 1);

    {
        let conn = Connection::open(&target_db).unwrap();
        assert_eq!(count(&conn, "SELECT count(*) FROM logical_assets"), 4);
        assert_eq!(
            count(&conn, "SELECT count(*) FROM libraries WHERE merge_state='merged_attached'"),
            1
        );
        let alias_target: String = conn
            .query_row(
                "SELECT canonical_asset_id FROM asset_id_aliases WHERE old_asset_id=?1 AND reason='library_merge_dedup'",
                [&src_shared_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(alias_target, canonical_id);
        let canon_files: i64 = conn
            .query_row(
                "SELECT count(*) FROM file_instances WHERE asset_id=?1",
                [&canonical_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(canon_files, 2);
        assert_eq!(count(&conn, "SELECT count(*) FROM albums"), 1);
        assert_eq!(count(&conn, "SELECT count(*) FROM album_assets"), 3);
        let remapped_album_link: i64 = conn
            .query_row(
                "SELECT count(*) FROM album_assets WHERE album_id='alb-src-1' AND asset_id=?1",
                [&canonical_id],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(remapped_album_link, 1);
    }

    // Re-merging an already attached library must fail with MERGE_CONFLICT.
    let conflict = target_engine
        .merge(LibraryMergeParams {
            target_library_id: target_lib.clone(),
            source_library_db_path: source_db.to_string_lossy().into(),
        })
        .unwrap_err();
    assert_eq!(conflict.to_string(), "MERGE_CONFLICT");

    // Unmerge with standalone detached DB export.
    let unmerged = target_engine
        .unmerge(LibraryUnmergeParams {
            target_library_id: target_lib.clone(),
            attached_library_id: source_lib.clone(),
            export_detached_db_path: Some(detached_db.to_string_lossy().into()),
        })
        .unwrap();
    assert_eq!(unmerged["detached_assets"], 2);
    assert_eq!(unmerged["detached_albums"], 1);

    // Verify target DB is cleanly restored to its original 2 assets.
    {
        let conn = Connection::open(&target_db).unwrap();
        assert_eq!(count(&conn, "SELECT count(*) FROM logical_assets"), 2);
        assert_eq!(count(&conn, "SELECT count(*) FROM watch_roots"), 1);
        assert_eq!(count(&conn, "SELECT count(*) FROM file_instances"), 2);
        assert_eq!(count(&conn, "SELECT count(*) FROM albums"), 0);
        assert_eq!(count(&conn, "SELECT count(*) FROM album_assets"), 0);
        let state: String = conn
            .query_row(
                "SELECT merge_state FROM libraries WHERE library_id=?1",
                [&source_lib],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(state, "detached");
    }

    // Verify standalone detached DB contains active library + detached data.
    {
        let conn = Connection::open(&detached_db).unwrap();
        let (state, is_primary): (String, i64) = conn
            .query_row(
                "SELECT merge_state, is_primary FROM libraries WHERE library_id=?1",
                [&source_lib],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap();
        assert_eq!(state, "active");
        assert_eq!(is_primary, 1);
        assert_eq!(count(&conn, "SELECT count(*) FROM watch_roots"), 1);
        assert_eq!(count(&conn, "SELECT count(*) FROM logical_assets"), 3);
        assert_eq!(count(&conn, "SELECT count(*) FROM file_instances"), 3);
        assert_eq!(count(&conn, "SELECT count(*) FROM asset_signals"), 1);
        assert_eq!(count(&conn, "SELECT count(*) FROM albums"), 1);
        assert_eq!(count(&conn, "SELECT count(*) FROM album_assets"), 3);
        assert_eq!(count(&conn, "SELECT count(*) FROM fts_asset_search"), 3);
    }

    // Unmerging an already detached library must fail with MERGE_CONFLICT.
    let second_unmerge = target_engine
        .unmerge(LibraryUnmergeParams {
            target_library_id: target_lib,
            attached_library_id: source_lib,
            export_detached_db_path: None,
        })
        .unwrap_err();
    assert_eq!(second_unmerge.to_string(), "MERGE_CONFLICT");
}

#[test]
fn export_index_and_import_remap_handles_moved_missing_and_untracked() {
    let dir = tempdir().unwrap();
    let orig_root = dir.path().join("orig_photos");
    fs::create_dir_all(orig_root.join("keep")).unwrap();
    fs::create_dir_all(orig_root.join("sub")).unwrap();
    fs::create_dir_all(orig_root.join("gone")).unwrap();
    fs::write(orig_root.join("keep/a.jpg"), b"photo-a-content-001").unwrap();
    fs::write(orig_root.join("sub/b.jpg"), b"photo-b-content-002-moved").unwrap();
    fs::write(orig_root.join("gone/c.jpg"), b"photo-c-content-003-missing").unwrap();

    let src_db = dir.path().join("src.sqlite");
    let src_engine = Engine::open(&src_db).unwrap();
    let lib_id = src_engine
        .library_create(LibraryCreateParams {
            name: "跨设备测试库".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![orig_root.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    // Attach thumbnail metadata + OCR signal + album.
    {
        let conn = Connection::open(&src_db).unwrap();
        let a_id: String = conn
            .query_row("SELECT asset_id FROM logical_assets WHERE primary_filename='a.jpg'", [], |r| r.get(0))
            .unwrap();
        conn.execute(
            "UPDATE logical_assets SET thumb_rel_path='thumbs/a.webp', thumb_width=320, thumb_height=240 WHERE asset_id=?1",
            [&a_id],
        )
        .unwrap();
        let now = "2026-01-02T00:00:00Z";
        conn.execute(
            "INSERT INTO asset_signals(signal_id,asset_id,signal_type,extractor_name,extractor_version,confidence,text_summary,payload_json,created_at,updated_at)
             VALUES('sig-a',?1,'ocr_text','vision','1.0',0.9,'测试文字','{\"ok\":true}',?2,?2)",
            params![a_id, now],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO albums(album_id,origin_library_id,title,album_kind,cover_asset_id,sort_order,created_at,updated_at)
             VALUES('alb-exp',?1,'精选','user_manual',?2,0,?3,?3)",
            params![lib_id, a_id, now],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO album_assets(album_id,asset_id,origin_library_id,added_at,sort_order)
             VALUES('alb-exp',?1,?2,?3,0)",
            params![a_id, lib_id, now],
        )
        .unwrap();
    }

    let pkg_no_thumb = dir.path().join("exports/no_thumb.json");
    let pkg_with_thumb = dir.path().join("exports/with_thumb.json");
    let pkg_with_thumb_2 = dir.path().join("exports/with_thumb_2.json");

    src_engine
        .export_index(LibraryExportIndexParams {
            library_id: lib_id.clone(),
            output_path: pkg_no_thumb.to_string_lossy().into(),
            include_thumbnails: false,
        })
        .unwrap();
    let exp1 = src_engine
        .export_index(LibraryExportIndexParams {
            library_id: lib_id.clone(),
            output_path: pkg_with_thumb.to_string_lossy().into(),
            include_thumbnails: true,
        })
        .unwrap();
    let exp2 = src_engine
        .export_index(LibraryExportIndexParams {
            library_id: lib_id.clone(),
            output_path: pkg_with_thumb_2.to_string_lossy().into(),
            include_thumbnails: true,
        })
        .unwrap();
    assert_eq!(exp1["manifest_blake3"], exp2["manifest_blake3"]);

    let no_thumb_json: Value = serde_json::from_slice(&fs::read(&pkg_no_thumb).unwrap()).unwrap();
    assert!(no_thumb_json["logical_assets"]
        .as_array()
        .unwrap()
        .iter()
        .all(|a| a["thumb_rel_path"].is_null()));
    let with_thumb_json: Value = serde_json::from_slice(&fs::read(&pkg_with_thumb).unwrap()).unwrap();
    assert!(with_thumb_json["logical_assets"]
        .as_array()
        .unwrap()
        .iter()
        .any(|a| a["thumb_rel_path"] == "thumbs/a.webp"));

    // Prepare moved target directory: a.jpg at same rel_path, b.jpg moved+renamed, c.jpg missing, d.jpg untracked.
    let moved_root = dir.path().join("moved_drive");
    fs::create_dir_all(moved_root.join("keep")).unwrap();
    fs::create_dir_all(moved_root.join("renamed_dir")).unwrap();
    fs::create_dir_all(moved_root.join("brand_new")).unwrap();
    fs::write(moved_root.join("keep/a.jpg"), b"photo-a-content-001").unwrap();
    fs::write(moved_root.join("renamed_dir/b_moved.jpg"), b"photo-b-content-002-moved").unwrap();
    fs::write(moved_root.join("brand_new/d.jpg"), b"brand-new-untracked-photo").unwrap();

    // Case 1: auto_link_untracked = false
    let remap_db_1 = dir.path().join("remap1.sqlite");
    let remap_engine_1 = Engine::open(&remap_db_1).unwrap();
    let res1 = remap_engine_1
        .import_remap(LibraryImportRemapParams {
            package_path: pkg_with_thumb.to_string_lossy().into(),
            target_root_paths: vec![moved_root.to_string_lossy().into()],
            auto_link_untracked: false,
        })
        .unwrap();
    assert_eq!(res1["library_id"], lib_id);
    assert_eq!(res1["remapped_files"], 2);
    assert_eq!(res1["missing_files"], 1);
    let untracked1 = res1["untracked_discovered_paths"].as_array().unwrap();
    assert_eq!(untracked1.len(), 1);
    assert!(untracked1[0].as_str().unwrap().ends_with("d.jpg"));

    {
        let conn = Connection::open(&remap_db_1).unwrap();
        assert_eq!(count(&conn, "SELECT count(*) FROM logical_assets"), 3);
        assert_eq!(
            count(&conn, "SELECT count(*) FROM file_instances WHERE hash_state='missing'"),
            1
        );
        assert_eq!(
            count(&conn, "SELECT count(*) FROM file_instances WHERE hash_state!='missing'"),
            2
        );
        assert_eq!(count(&conn, "SELECT count(*) FROM asset_signals"), 1);
        assert_eq!(count(&conn, "SELECT count(*) FROM albums"), 1);
        assert_eq!(count(&conn, "SELECT count(*) FROM album_assets"), 1);
    }

    // Case 2: auto_link_untracked = true
    let remap_db_2 = dir.path().join("remap2.sqlite");
    let remap_engine_2 = Engine::open(&remap_db_2).unwrap();
    let res2 = remap_engine_2
        .import_remap(LibraryImportRemapParams {
            package_path: pkg_with_thumb.to_string_lossy().into(),
            target_root_paths: vec![moved_root.to_string_lossy().into()],
            auto_link_untracked: true,
        })
        .unwrap();
    assert_eq!(res2["remapped_files"], 2);
    assert_eq!(res2["missing_files"], 1);
    assert_eq!(res2["untracked_discovered_paths"].as_array().unwrap().len(), 1);
    {
        let conn = Connection::open(&remap_db_2).unwrap();
        assert_eq!(count(&conn, "SELECT count(*) FROM logical_assets"), 4);
    }
}

#[test]
fn error_cases_return_contract_error_codes() {
    let dir = tempdir().unwrap();
    let db_path = dir.path().join("err.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib_id = engine
        .library_create(LibraryCreateParams {
            name: "错误码测试库".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    assert_eq!(
        engine
            .mount_root(LibraryMountRootParams {
                library_id: "lib-missing".into(),
                abs_path: dir.path().to_string_lossy().into(),
                display_name: None,
                auto_ingest_new: None,
            })
            .unwrap_err()
            .to_string(),
        "LIBRARY_NOT_FOUND"
    );

    assert_eq!(
        engine
            .merge(LibraryMergeParams {
                target_library_id: lib_id.clone(),
                source_library_db_path: dir.path().join("nope.sqlite").to_string_lossy().into(),
            })
            .unwrap_err()
            .to_string(),
        "LIBRARY_NOT_FOUND"
    );

    assert_eq!(
        engine
            .merge(LibraryMergeParams {
                target_library_id: "lib-missing".into(),
                source_library_db_path: db_path.to_string_lossy().into(),
            })
            .unwrap_err()
            .to_string(),
        "LIBRARY_NOT_FOUND"
    );

    // Merging a library into itself must produce MERGE_CONFLICT.
    assert_eq!(
        engine
            .merge(LibraryMergeParams {
                target_library_id: lib_id.clone(),
                source_library_db_path: db_path.to_string_lossy().into(),
            })
            .unwrap_err()
            .to_string(),
        "MERGE_CONFLICT"
    );

    assert_eq!(
        engine
            .unmerge(LibraryUnmergeParams {
                target_library_id: "lib-missing".into(),
                attached_library_id: lib_id.clone(),
                export_detached_db_path: None,
            })
            .unwrap_err()
            .to_string(),
        "LIBRARY_NOT_FOUND"
    );

    assert_eq!(
        engine
            .unmerge(LibraryUnmergeParams {
                target_library_id: lib_id.clone(),
                attached_library_id: "lib-nonexistent".into(),
                export_detached_db_path: None,
            })
            .unwrap_err()
            .to_string(),
        "LIBRARY_NOT_FOUND"
    );

    assert_eq!(
        engine
            .export_index(LibraryExportIndexParams {
                library_id: "lib-missing".into(),
                output_path: dir.path().join("out.json").to_string_lossy().into(),
                include_thumbnails: false,
            })
            .unwrap_err()
            .to_string(),
        "LIBRARY_NOT_FOUND"
    );

    let bad_json = dir.path().join("bad.json");
    fs::write(&bad_json, b"{not-valid-json").unwrap();
    assert_eq!(
        engine
            .import_remap(LibraryImportRemapParams {
                package_path: bad_json.to_string_lossy().into(),
                target_root_paths: vec![],
                auto_link_untracked: false,
            })
            .unwrap_err()
            .to_string(),
        "INVALID_PARAMS"
    );
}
