use potags_core::{
    models::{
        AlbumsListParams, AssetsDetailParams, AssetsListParams, JobsParams, SearchFilters,
        SearchQueryParams, SetPolicyParams,
    },
    Engine,
};
use rusqlite::{params, Connection};
use serde_json::json;
use tempfile::tempdir;

fn seed_query_fixture() -> (tempfile::TempDir, Engine) {
    let dir = tempdir().unwrap();
    let db_path = dir.path().join("query_ops.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let conn = Connection::open(&db_path).unwrap();
    let now = "2026-06-01T00:00:00Z";

    conn.execute(
        "INSERT INTO libraries(library_id, name, is_primary, merge_state, created_at, updated_at)
         VALUES
         ('lib-main', '主库', 1, 'active', ?1, ?1),
         ('lib-attached', '合并外置库', 0, 'merged_attached', ?1, ?1)",
        [now],
    )
    .unwrap();

    conn.execute(
        "INSERT INTO watch_roots(root_id, library_id, display_name, abs_path, is_online, auto_ingest_new, created_at)
         VALUES
         ('root-online', 'lib-main', 'SSD', '/Volumes/ZHUOLIN/Online', 1, 1, ?1),
         ('root-offline', 'lib-main', 'USB', '/Volumes/USB/Offline', 0, 1, ?1),
         ('root-attached', 'lib-attached', 'Merged', '/Volumes/ZHUOLIN/Merged', 1, 1, ?1)",
        [now],
    )
    .unwrap();

    let assets = [
        (
            "asset-online-ocr",
            "lib-main",
            "photo",
            "street_sign.jpg",
            "2025-01-10T08:00:00Z",
            "2025-01-10T09:00:00Z",
            1,
            "camera_original",
            0,
        ),
        (
            "asset-offline-dup",
            "lib-main",
            "photo",
            "render_dup.png",
            "2025-06-15T12:00:00Z",
            "2025-06-15T12:30:00Z",
            0,
            "ai_generated",
            0,
        ),
        (
            "asset-video-blurry",
            "lib-main",
            "video",
            "clip_blur.mov",
            "2025-11-20T18:00:00Z",
            "2025-11-20T18:10:00Z",
            0,
            "unknown",
            0,
        ),
        (
            "asset-merged",
            "lib-attached",
            "photo",
            "attached_photo.jpg",
            "2025-06-20T10:00:00Z",
            "2025-06-20T11:00:00Z",
            0,
            "c2pa_verified",
            0,
        ),
        (
            "asset-deleted",
            "lib-main",
            "photo",
            "deleted.jpg",
            "2025-06-15T13:00:00Z",
            "2025-06-15T13:00:00Z",
            1,
            "camera_original",
            1,
        ),
    ];

    for (id, lib, kind, name, captured, imported, fav, prov, deleted) in assets {
        conn.execute(
            "INSERT INTO logical_assets(
                asset_id, origin_library_id, media_kind, primary_filename,
                captured_at, imported_at, is_favorite, ai_provenance_kind,
                is_deleted, updated_at
             ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
            params![id, lib, kind, name, captured, imported, fav, prov, deleted, now],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO fts_asset_search(
                asset_id, primary_filename, location_label, ocr_text, ai_provenance_text, tags_text
             ) VALUES(?1, ?2, '', '', '', '')",
            params![id, name],
        )
        .unwrap();
    }

    conn.execute(
        "INSERT INTO file_instances(
            file_id, asset_id, watch_root_id, rel_path, role, mime_type,
            byte_size, mtime_ns, quick_hash, hash_state, created_at
         ) VALUES
         ('f-1', 'asset-online-ocr', 'root-online', 'a.jpg', 'primary', 'image/jpeg', 100, 1, 'q1', 'verified', ?1),
         ('f-2', 'asset-offline-dup', 'root-offline', 'b.png', 'primary', 'image/png', 200, 1, 'q2', 'pending', ?1),
         ('f-3', 'asset-video-blurry', 'root-online', 'c.mov', 'primary', 'video/quicktime', 300, 1, 'q3', 'verified', ?1),
         ('f-4', 'asset-merged', 'root-attached', 'd.jpg', 'primary', 'image/jpeg', 400, 1, 'q4', 'verified', ?1),
         ('f-5', 'asset-deleted', 'root-online', 'e.jpg', 'primary', 'image/jpeg', 500, 1, 'q5', 'verified', ?1)",
        [now],
    )
    .unwrap();

    conn.execute(
        "INSERT INTO asset_signals(
            signal_id, asset_id, signal_type, extractor_name, extractor_version,
            confidence, text_summary, payload_json, created_at, updated_at
         ) VALUES
         ('sig-dup', 'asset-offline-dup', 'phash', 'potags_phash', '1', 1.0, 'duplicate', '{\"is_duplicate\":true}', ?1, ?1),
         ('sig-blur', 'asset-video-blurry', 'quality_score', 'potags_quality', '1', 0.2, 'blurry', '{\"is_blurry\":true}', ?1, ?1)",
        [now],
    )
    .unwrap();

    conn.execute(
        "INSERT INTO albums(album_id, origin_library_id, title, album_kind, sort_order, created_at, updated_at)
         VALUES('album-user-1', 'lib-main', '精选相簿', 'user_manual', 1, ?1, ?1)",
        [now],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO album_assets(album_id, asset_id, origin_library_id, added_at, sort_order)
         VALUES
         ('album-user-1', 'asset-online-ocr', 'lib-main', ?1, 0),
         ('album-user-1', 'asset-offline-dup', 'lib-main', ?1, 1),
         ('album-user-1', 'asset-deleted', 'lib-main', ?1, 2)",
        [now],
    )
    .unwrap();

    engine
        .upsert_signal(json!({
            "asset_id": "asset-online-ocr",
            "signal_type": "ocr_text",
            "extractor_name": "apple_vision",
            "extractor_version": "1",
            "confidence": 0.96,
            "text_summary": "环岛路咖啡馆发票",
            "payload_json": { "lines": [] }
        }))
        .unwrap();

    (dir, engine)
}

#[test]
fn assets_list_supports_user_and_smart_albums_pagination_and_real_flags() {
    let (_dir, engine) = seed_query_fixture();

    let page1 = engine
        .assets_list(AssetsListParams {
            library_id: "lib-main".into(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 2,
        })
        .unwrap();
    assert_eq!(page1["total_count"], 4);
    assert_eq!(page1["items"].as_array().unwrap().len(), 2);
    assert_eq!(page1["next_cursor"], "2");

    let page2 = engine
        .assets_list(AssetsListParams {
            library_id: "lib-main".into(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: Some("2".into()),
            limit: 2,
        })
        .unwrap();
    assert_eq!(page2["items"].as_array().unwrap().len(), 2);
    assert!(page2["next_cursor"].is_null());

    let user_album = engine
        .assets_list(AssetsListParams {
            library_id: "lib-main".into(),
            album_id: Some("album-user-1".into()),
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 20,
        })
        .unwrap();
    assert_eq!(user_album["total_count"], 2);
    assert_eq!(user_album["items"].as_array().unwrap().len(), 2);

    let offline = engine
        .assets_list(AssetsListParams {
            library_id: "lib-main".into(),
            album_id: Some("smart-offline".into()),
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 20,
        })
        .unwrap();
    assert_eq!(offline["total_count"], 1);
    assert_eq!(offline["items"][0]["asset_id"], "asset-offline-dup");
    assert_eq!(offline["items"][0]["is_online"], false);
    assert_eq!(offline["items"][0]["hash_state"], "pending");

    let has_ocr = engine
        .assets_list(AssetsListParams {
            library_id: "lib-main".into(),
            album_id: Some("smart-has-ocr".into()),
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 20,
        })
        .unwrap();
    assert_eq!(has_ocr["total_count"], 1);
    assert_eq!(has_ocr["items"][0]["asset_id"], "asset-online-ocr");
    assert_eq!(has_ocr["items"][0]["is_online"], true);
    assert_eq!(has_ocr["items"][0]["hash_state"], "verified");

    let duplicates = engine
        .assets_list(AssetsListParams {
            library_id: "lib-main".into(),
            album_id: Some("smart-duplicates".into()),
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 20,
        })
        .unwrap();
    assert_eq!(duplicates["total_count"], 1);
    assert_eq!(duplicates["items"][0]["asset_id"], "asset-offline-dup");

    let blurry = engine
        .assets_list(AssetsListParams {
            library_id: "lib-main".into(),
            album_id: Some("smart-blurry".into()),
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 20,
        })
        .unwrap();
    assert_eq!(blurry["total_count"], 1);
    assert_eq!(blurry["items"][0]["asset_id"], "asset-video-blurry");
}

#[test]
fn albums_computes_real_counts_for_all_smart_and_user_albums() {
    let (_dir, engine) = seed_query_fixture();
    let result = engine
        .albums(AlbumsListParams {
            library_id: "lib-main".into(),
        })
        .unwrap();

    let count_of = |id: &str| -> i64 {
        result["smart_albums"]
            .as_array()
            .unwrap()
            .iter()
            .find(|album| album["album_id"] == id)
            .unwrap()["asset_count"]
            .as_i64()
            .unwrap()
    };

    assert_eq!(count_of("smart-photos"), 2);
    assert_eq!(count_of("smart-videos"), 1);
    assert_eq!(count_of("smart-recent"), 3);
    assert_eq!(count_of("smart-camera"), 2);
    assert_eq!(count_of("smart-ai-generated"), 0);
    assert_eq!(count_of("smart-has-ocr"), 1);
    assert_eq!(count_of("smart-offline"), 1);
    assert_eq!(count_of("smart-favorites"), 1);
    assert_eq!(count_of("smart-duplicates"), 0);
    assert_eq!(count_of("smart-blurry"), 1);

    let user_albums = result["user_albums"].as_array().unwrap();
    assert_eq!(user_albums.len(), 1);
    assert_eq!(user_albums[0]["album_id"], "album-user-1");
    assert_eq!(user_albums[0]["asset_count"], 1);
}

#[test]
fn search_supports_chinese_fts_and_date_range_filters() {
    let (_dir, engine) = seed_query_fixture();

    let chinese = engine
        .search(SearchQueryParams {
            library_id: "lib-main".into(),
            query: "咖啡馆".into(),
            filters: None,
            limit: 10,
        })
        .unwrap();
    assert_eq!(chinese["total_matched"], 1);
    assert_eq!(chinese["items"][0]["asset_id"], "asset-online-ocr");

    let date_only = engine
        .search(SearchQueryParams {
            library_id: "lib-main".into(),
            query: "".into(),
            filters: Some(SearchFilters {
                ai_provenance_kind: None,
                media_kind: None,
                has_ocr: None,
                date_from: Some("2025-06-01".into()),
                date_to: Some("2025-06-15".into()),
            }),
            limit: 10,
        })
        .unwrap();
    assert_eq!(date_only["total_matched"], 1);
    assert_eq!(date_only["items"][0]["asset_id"], "asset-offline-dup");
    assert_eq!(date_only["items"][0]["is_online"], false);

    let june_range = engine
        .search(SearchQueryParams {
            library_id: "lib-main".into(),
            query: " ".into(),
            filters: Some(SearchFilters {
                ai_provenance_kind: None,
                media_kind: Some("photo".into()),
                has_ocr: Some(false),
                date_from: Some("2025-06-01".into()),
                date_to: Some("2025-06-30".into()),
            }),
            limit: 10,
        })
        .unwrap();
    assert_eq!(june_range["total_matched"], 2);
}

#[test]
fn jobs_status_and_set_policy_reflect_real_global_policy() {
    let (dir, engine) = seed_query_fixture();
    let conn = Connection::open(dir.path().join("query_ops.sqlite")).unwrap();
    let now = "2026-06-01T00:00:00Z";
    conn.execute(
        "INSERT INTO background_jobs(
            job_id, library_id, job_type, title, status, schedule_policy,
            total_items, processed_items, failed_items, current_item_label, created_at, updated_at
         ) VALUES
         ('job-1', 'lib-main', 'blake3_hash', '指纹计算', 'queued', 'idle_only', 10, 4, 0, 'a.jpg', ?1, ?1),
         ('job-2', 'lib-main', 'ocr_extract', '文字识别', 'completed', 'idle_only', 10, 10, 0, 'done', ?1, ?1)",
        [now],
    )
    .unwrap();

    let idle = engine
        .jobs_status(JobsParams {
            library_id: "lib-main".into(),
        })
        .unwrap();
    assert_eq!(idle["global_policy"], "idle_only");

    engine
        .set_policy(SetPolicyParams {
            library_id: "lib-main".into(),
            policy: "immediate".into(),
        })
        .unwrap();
    let immediate = engine
        .jobs_status(JobsParams {
            library_id: "lib-main".into(),
        })
        .unwrap();
    assert_eq!(immediate["global_policy"], "immediate");

    engine
        .set_policy(SetPolicyParams {
            library_id: "lib-main".into(),
            policy: "auto".into(),
        })
        .unwrap();
    let auto_status = engine
        .jobs_status(JobsParams {
            library_id: "lib-main".into(),
        })
        .unwrap();
    assert_eq!(auto_status["global_policy"], "auto");
    assert!(auto_status["resource_budget"]["auto_tier_label"].as_str().is_some());

    engine
        .set_policy(SetPolicyParams {
            library_id: "lib-main".into(),
            policy: "paused".into(),
        })
        .unwrap();
    let paused = engine
        .jobs_status(JobsParams {
            library_id: "lib-main".into(),
        })
        .unwrap();
    assert_eq!(paused["global_policy"], "paused");

    let invalid = engine.set_policy(SetPolicyParams {
        library_id: "lib-main".into(),
        policy: "turbo".into(),
    });
    assert_eq!(invalid.unwrap_err().to_string(), "INVALID_PARAMS");
}

#[test]
fn asset_detail_resolves_aliases_and_aggregates_file_state() {
    let (dir, engine) = seed_query_fixture();
    let conn = Connection::open(dir.path().join("query_ops.sqlite")).unwrap();
    let now = "2026-06-01T00:00:00Z";
    conn.execute(
        "INSERT INTO asset_id_aliases(old_asset_id, canonical_asset_id, reason, created_at)
         VALUES('temp:old-id', 'asset-online-ocr', 'blake3_promotion', ?1)",
        [now],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO file_instances(
            file_id, asset_id, watch_root_id, rel_path, role, mime_type,
            byte_size, mtime_ns, quick_hash, hash_state, created_at
         ) VALUES('f-1-sidecar', 'asset-online-ocr', 'root-offline', 'a.xmp', 'xmp_sidecar', 'application/rdf+xml', 50, 1, 'qx', 'pending', ?1)",
        [now],
    )
    .unwrap();

    let detail = engine
        .asset_detail(AssetsDetailParams {
            asset_id: "temp:old-id".into(),
        })
        .unwrap();
    assert_eq!(detail["asset"]["asset_id"], "asset-online-ocr");
    assert_eq!(detail["asset"]["is_online"], true);
    assert_eq!(detail["asset"]["hash_state"], "pending");
    assert_eq!(detail["files"].as_array().unwrap().len(), 2);
    let signals = detail["signals"].as_array().unwrap();
    assert!(!signals.is_empty());
    assert!(signals[0]["signal_id"].as_str().is_some_and(|s| !s.is_empty()));

    let missing = engine.asset_detail(AssetsDetailParams {
        asset_id: "nonexistent".into(),
    });
    assert_eq!(missing.unwrap_err().to_string(), "ASSET_NOT_FOUND");
}

#[test]
fn smart_qrcodes_and_all_roots_online_albums_work() {
    let (dir, engine) = seed_query_fixture();
    let conn = Connection::open(dir.path().join("query_ops.sqlite")).unwrap();
    let now = "2026-06-01T00:00:00Z";
    conn.execute(
        "INSERT INTO asset_signals(
            signal_id, asset_id, signal_type, extractor_name, extractor_version,
            confidence, text_summary, payload_json, created_at, updated_at
         ) VALUES
         ('sig-qr-1', 'asset-online-ocr', 'ocr_text', 'apple_vision_qr', '1', 1.0, 'https://example.com', '{\"has_qr_code\":true}', ?1, ?1),
         ('sig-qr-off', 'asset-offline-dup', 'ocr_text', 'apple_vision_qr', '1', 1.0, 'off', '{\"has_qr_code\":true}', ?1, ?1),
         ('sig-qr-false', 'asset-video-blurry', 'ocr_text', 'apple_vision_qr', '1', 1.0, '', '{\"has_qr_code\":false}', ?1, ?1)",
        [now],
    )
    .unwrap();

    let albums = engine.albums(AlbumsListParams { library_id: "lib-main".into() }).unwrap();
    let smart = albums["smart_albums"].as_array().unwrap();
    assert_eq!(smart.len(), 13);
    let qr_album = smart.iter().find(|a| a["album_id"] == "smart-qrcodes").unwrap();
    assert_eq!(qr_album["asset_count"], 1);

    let qr_list = engine
        .assets_list(AssetsListParams {
            library_id: "lib-main".into(),
            album_id: Some("smart-qrcodes".into()),
            ai_provenance_kind: None,
            online_only: Some(true),
            cursor: None,
            limit: 20,
        })
        .unwrap();
    assert_eq!(qr_list["total_count"], 1);
    assert_eq!(qr_list["items"][0]["asset_id"], "asset-online-ocr");

    let qr_list_all = engine
        .assets_list(AssetsListParams {
            library_id: "lib-main".into(),
            album_id: Some("smart-qrcodes".into()),
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 20,
        })
        .unwrap();
    assert_eq!(qr_list_all["total_count"], 2);

    // Mark all watch roots online -> fast-path must yield identical counts and c_offline = 0
    conn.execute("UPDATE watch_roots SET is_online = 1", []).unwrap();
    let online_albums = engine.albums(AlbumsListParams { library_id: "lib-main".into() }).unwrap();
    let online_smart = online_albums["smart_albums"].as_array().unwrap();
    let count_of = |id: &str| {
        online_smart.iter().find(|a| a["album_id"] == id).unwrap()["asset_count"].as_i64().unwrap()
    };
    assert_eq!(count_of("smart-qrcodes"), 2);
    assert_eq!(count_of("smart-offline"), 0);
    assert_eq!(count_of("smart-recent"), 4);
}

#[test]
fn places_points_returns_only_geotagged_visible_assets_ordered_by_instant() {
    let (dir, engine) = seed_query_fixture();
    let conn = Connection::open(dir.path().join("query_ops.sqlite")).unwrap();
    conn.execute(
        "UPDATE logical_assets SET gps_lat = 31.23, gps_lon = 121.47, location_label = '上海' WHERE asset_id = 'asset-online-ocr'",
        [],
    )
    .unwrap();
    conn.execute(
        "UPDATE logical_assets SET gps_lat = 35.68, gps_lon = 139.76, location_label = 'Tokyo', thumb_rel_path = 't/m.jpg' WHERE asset_id = 'asset-merged'",
        [],
    )
    .unwrap();
    conn.execute(
        "UPDATE logical_assets SET gps_lat = 10.0, gps_lon = 20.0 WHERE asset_id = 'asset-deleted'",
        [],
    )
    .unwrap();
    conn.execute(
        "UPDATE logical_assets SET gps_lat = 12.0, gps_lon = 22.0, vault_state = 'encrypted_vault' WHERE asset_id = 'asset-offline-dup'",
        [],
    )
    .unwrap();

    let res = engine.places_points(json!({ "library_id": "lib-main" })).unwrap();
    assert_eq!(res["total_count"], 2);
    let items = res["items"].as_array().unwrap();
    assert_eq!(items.len(), 2);
    // asset-merged (2025-06-20) is newer than asset-online-ocr (2025-01-10)
    assert_eq!(items[0]["asset_id"], "asset-merged");
    assert_eq!(items[0]["gps_latitude"], 35.68);
    assert_eq!(items[0]["gps_longitude"], 139.76);
    assert_eq!(items[0]["thumb_rel_path"], "t/m.jpg");
    assert_eq!(items[0]["is_online"], true);
    assert_eq!(items[1]["asset_id"], "asset-online-ocr");
    assert!(items[1]["thumb_rel_path"].is_null());

    let limited = engine.places_points(json!({ "library_id": "lib-main", "limit": 1 })).unwrap();
    assert_eq!(limited["items"].as_array().unwrap().len(), 1);
    assert_eq!(limited["total_count"], 2);
}

#[test]
fn jobs_status_coerces_null_label_and_caches_capability_counts() {
    let (dir, engine) = seed_query_fixture();
    let conn = Connection::open(dir.path().join("query_ops.sqlite")).unwrap();
    let now = "2026-06-01T00:00:00Z";
    conn.execute(
        "INSERT INTO background_jobs(
            job_id, library_id, job_type, title, status, schedule_policy,
            total_items, processed_items, failed_items, current_item_label, created_at, updated_at
         ) VALUES('job-null-lbl', 'lib-main', 'blake3_hash', '指纹', 'queued', 'idle_only', 1, 0, 0, NULL, ?1, ?1)",
        [now],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
         VALUES
         ('asset-online-ocr', 'core_vision', '1', 'done', ?1),
         ('asset-merged', 'core_vision', '1', 'failed', ?1)",
        [now],
    )
    .unwrap();

    let status = engine.jobs_status(JobsParams { library_id: "lib-main".into() }).unwrap();
    let job = status["jobs"].as_array().unwrap().iter().find(|j| j["job_id"] == "job-null-lbl").unwrap();
    assert_eq!(job["current_item_label"], "");
    assert_eq!(status["capability_counts"]["core_vision"]["done"], 1);
    assert_eq!(status["capability_counts"]["core_vision"]["failed"], 1);
}

#[test]
fn db_init_sets_page_size_drops_redundant_indexes_and_compacts_face_json() {
    let dir = tempdir().unwrap();
    let db_path = dir.path().join("schema_opt.sqlite");
    {
        let _eng = Engine::open(&db_path).unwrap();
    }
    let conn = Connection::open(&db_path).unwrap();
    let page_size: i64 = conn.query_row("PRAGMA page_size", [], |r| r.get(0)).unwrap();
    let auto_vacuum: i64 = conn.query_row("PRAGMA auto_vacuum", [], |r| r.get(0)).unwrap();
    let rev: String = conn
        .query_row("SELECT value FROM schema_meta WHERE key = 'backend_internal_schema_rev'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(page_size, 8192);
    assert_eq!(auto_vacuum, 2);
    assert_eq!(rev, "3");

    for dropped in [
        "idx_semantic_vectors_lib_model",
        "idx_analysis_face_observations_identity",
        "idx_analysis_face_identities_library",
        "idx_assets_lib_del_cap",
        "idx_assets_lib_vault_ts",
    ] {
        let exists: i64 = conn
            .query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='index' AND name=?1)", [dropped], |r| r.get(0))
            .unwrap();
        assert_eq!(exists, 0, "redundant index {dropped} must be absent");
    }
    for partial in ["idx_signals_priv_doc", "idx_signals_priv_vault", "idx_signals_qr_active"] {
        let exists: i64 = conn
            .query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='index' AND name=?1)", [partial], |r| r.get(0))
            .unwrap();
        assert_eq!(exists, 1, "partial index {partial} must exist");
    }

    // Simulate legacy DB: clear schema rev, recreate a redundant index, seed bloated face JSON
    conn.execute("DELETE FROM schema_meta WHERE key = 'backend_internal_schema_rev'", []).unwrap();
    conn.execute("CREATE INDEX idx_semantic_vectors_lib_model ON analysis_semantic_vectors(library_id, model_name)", []).unwrap();
    conn.execute(
        "INSERT INTO analysis_face_observations(asset_id, face_ordinal, library_id, identity_id, embedding_json, bbox_json, confidence, created_at, embedding_blob)
         VALUES('a1', 0, 'l1', 'id1', '[0.1,0.2,0.3,0.4]', '{}', 0.9, '2026-06-01', X'01020304')",
        [],
    )
    .unwrap();
    drop(conn);

    // Reopen runs rev 2 migration, then second reopen hits fast-path
    drop(Engine::open(&db_path).unwrap());
    drop(Engine::open(&db_path).unwrap());

    let conn2 = Connection::open(&db_path).unwrap();
    let idx_gone: i64 = conn2
        .query_row("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='index' AND name='idx_semantic_vectors_lib_model')", [], |r| r.get(0))
        .unwrap();
    assert_eq!(idx_gone, 0);
    let compact_json: String = conn2
        .query_row("SELECT embedding_json FROM analysis_face_observations WHERE asset_id = 'a1'", [], |r| r.get(0))
        .unwrap();
    assert_eq!(compact_json, "[]");
}
