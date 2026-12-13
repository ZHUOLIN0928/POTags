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

    assert_eq!(count_of("smart-photos"), 3);
    assert_eq!(count_of("smart-videos"), 1);
    assert_eq!(count_of("smart-recent"), 4);
    assert_eq!(count_of("smart-camera"), 2);
    assert_eq!(count_of("smart-ai-generated"), 1);
    assert_eq!(count_of("smart-has-ocr"), 1);
    assert_eq!(count_of("smart-offline"), 1);
    assert_eq!(count_of("smart-favorites"), 1);
    assert_eq!(count_of("smart-duplicates"), 1);
    assert_eq!(count_of("smart-blurry"), 1);

    let user_albums = result["user_albums"].as_array().unwrap();
    assert_eq!(user_albums.len(), 1);
    assert_eq!(user_albums[0]["album_id"], "album-user-1");
    assert_eq!(user_albums[0]["asset_count"], 2);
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

    let missing = engine.asset_detail(AssetsDetailParams {
        asset_id: "nonexistent".into(),
    });
    assert_eq!(missing.unwrap_err().to_string(), "ASSET_NOT_FOUND");
}
