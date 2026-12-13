use potags_core::{
    models::{AlbumsListParams, AssetsDetailParams, AssetsListParams, LibraryCreateParams, SearchFilters, SearchQueryParams},
    rpc::{dispatch, Request},
    Engine,
};
use rusqlite::{params, Connection};
use serde_json::json;
use std::fs;
use tempfile::tempdir;

fn rpc(engine: &Engine, method: &str, params: serde_json::Value) -> potags_core::rpc::Response {
    dispatch(
        engine,
        Request {
            jsonrpc: Some("2.0".into()),
            id: json!(1),
            method: method.into(),
            params,
        },
    )
}

#[test]
fn asset_album_job_people_and_video_jump_end_to_end() {
    let dir = tempdir().unwrap();
    let media = dir.path().join("media");
    fs::create_dir_all(&media).unwrap();
    let p1 = media.join("sunrise.jpg");
    let v1 = media.join("ride_clip.mp4");
    fs::write(&p1, b"photo-sunrise-bytes").unwrap();
    fs::write(&v1, b"video-ride-bytes").unwrap();

    let db_path = dir.path().join("pkg_d.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib_id = engine
        .library_create(LibraryCreateParams {
            name: "包D联调测试库".into(),
            db_dir: dir.path().join("db").to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    let listed = engine
        .assets_list(AssetsListParams {
            library_id: lib_id.clone(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 10,
        })
        .unwrap();
    let mut ids = std::collections::HashMap::new();
    for item in listed["items"].as_array().unwrap() {
        ids.insert(
            item["primary_filename"].as_str().unwrap().to_string(),
            item["asset_id"].as_str().unwrap().to_string(),
        );
    }
    let photo_id = ids["sunrise.jpg"].clone();
    let video_id = ids["ride_clip.mp4"].clone();

    // 1. assets.detail 应直接附带 abs_path 与 root_abs_path
    let detail = engine.asset_detail(AssetsDetailParams { asset_id: photo_id.clone() }).unwrap();
    assert_eq!(detail["files"][0]["abs_path"], p1.to_string_lossy().to_string());
    assert_eq!(detail["files"][0]["root_abs_path"], media.to_string_lossy().to_string());

    // 2. 收藏、评分、软删除（不删原图！）与恢复
    let upd = rpc(
        &engine,
        "assets.update",
        json!({ "asset_id": photo_id, "is_favorite": true, "rating": 5 }),
    )
    .result
    .unwrap();
    assert_eq!(upd["asset"]["is_favorite"], true);
    assert_eq!(upd["asset"]["rating"], 5);

    let trashed = rpc(&engine, "assets.trash", json!({ "asset_ids": [photo_id] })).result.unwrap();
    assert_eq!(trashed["trashed"], 1);
    assert!(p1.exists(), "soft delete must never delete original disk file");
    let wall_trashed = engine
        .assets_list(AssetsListParams {
            library_id: lib_id.clone(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 10,
        })
        .unwrap();
    assert_eq!(wall_trashed["total_count"], 1);

    let restored = rpc(&engine, "assets.restore", json!({ "asset_ids": [photo_id] })).result.unwrap();
    assert_eq!(restored["restored"], 1);
    let search_restored = engine
        .search(SearchQueryParams {
            library_id: lib_id.clone(),
            query: "sunrise".into(),
            filters: Some(SearchFilters::default()),
            limit: 10,
        })
        .unwrap();
    assert_eq!(search_restored["total_matched"], 1);

    // 3. 自定义相簿全套 CRUD
    let created = rpc(
        &engine,
        "albums.create",
        json!({ "library_id": lib_id, "title": "周末骑行" }),
    )
    .result
    .unwrap();
    let album_id = created["album_id"].as_str().unwrap().to_string();
    assert_eq!(
        rpc(&engine, "albums.add_assets", json!({ "album_id": album_id, "asset_ids": [photo_id, video_id] }))
            .result
            .unwrap()["added"],
        2
    );
    let _ = rpc(&engine, "albums.rename", json!({ "album_id": album_id, "title": "海边骑行" })).result.unwrap();
    let albs = engine.albums(AlbumsListParams { library_id: lib_id.clone() }).unwrap();
    assert_eq!(albs["user_albums"][0]["title"], "海边骑行");
    assert_eq!(albs["user_albums"][0]["asset_count"], 2);
    assert_eq!(
        rpc(&engine, "albums.remove_assets", json!({ "album_id": album_id, "asset_ids": [video_id] }))
            .result
            .unwrap()["removed"],
        1
    );
    assert_eq!(rpc(&engine, "albums.delete", json!({ "album_id": album_id })).result.unwrap()["deleted"], true);

    // 4. 单任务暂停/重试
    let jobs = rpc(&engine, "jobs.status", json!({ "library_id": lib_id })).result.unwrap();
    let job_id = jobs["jobs"][0]["job_id"].as_str().unwrap().to_string();
    assert_eq!(rpc(&engine, "jobs.toggle_pause", json!({ "job_id": job_id })).result.unwrap()["status"], "paused");
    assert_eq!(rpc(&engine, "jobs.retry", json!({ "job_id": job_id })).result.unwrap()["status"], "queued");

    // 5. 人物列表、收藏、隐藏、按人物查图与恢复隐藏
    {
        let conn = Connection::open(&db_path).unwrap();
        let now = "2026-12-13T15:30:00Z";
        conn.execute(
            "INSERT INTO analysis_face_identities(identity_id, library_id, display_name, embedding_json, sample_count, user_labeled, created_at, updated_at)
             VALUES('person-a', ?1, '小陈', '[0.1,0.2]', 1, 1, ?2, ?2)",
            params![lib_id, now],
        )
        .unwrap();
        conn.execute(
            "INSERT INTO analysis_face_observations(asset_id, face_ordinal, library_id, identity_id, embedding_json, bbox_json, confidence, created_at)
             VALUES(?1, 0, ?2, 'person-a', '[0.1,0.2]', '{\"x\":0.2,\"y\":0.2,\"width\":0.3,\"height\":0.3}', 0.96, ?3)",
            params![photo_id, lib_id, now],
        )
        .unwrap();
    }
    let plist = rpc(&engine, "people.list", json!({ "library_id": lib_id })).result.unwrap();
    assert_eq!(plist["people"].as_array().unwrap().len(), 1);
    assert_eq!(plist["people"][0]["name"], "小陈");
    let passets = rpc(&engine, "people.assets", json!({ "library_id": lib_id, "person_id": "person-a" })).result.unwrap();
    assert_eq!(passets["total_count"], 1);
    let _ = rpc(&engine, "people.update", json!({ "person_id": "person-a", "action": "favorite" })).result.unwrap();
    let _ = rpc(&engine, "people.update", json!({ "person_id": "person-a", "action": "hide" })).result.unwrap();
    let hidden_list = rpc(&engine, "people.list", json!({ "library_id": lib_id })).result.unwrap();
    assert_eq!(hidden_list["people"].as_array().unwrap().len(), 0);
    assert_eq!(hidden_list["hidden_count"], 1);
    let _ = rpc(&engine, "people.update", json!({ "library_id": lib_id, "action": "unhide_all" })).result.unwrap();
    assert_eq!(rpc(&engine, "people.list", json!({ "library_id": lib_id })).result.unwrap()["people"].as_array().unwrap().len(), 1);

    // 6. 搜视频直接返回 matched_segment 跳转时间戳
    let _ = engine
        .upsert_signal(json!({
            "asset_id": video_id,
            "signal_type": "exif_extended",
            "extractor_name": "potags_video_asr",
            "extractor_version": "1",
            "payload_json": {
                "locale": "zh-CN",
                "segments": [
                    { "start_ms": 8400, "end_ms": 12600, "text": "这段在深圳湾海滨绿道骑行", "confidence": 0.93 }
                ]
            }
        }))
        .unwrap();
    let vsearch = engine
        .search(SearchQueryParams {
            library_id: lib_id,
            query: "深圳湾".into(),
            filters: Some(SearchFilters { media_kind: Some("video".into()), ..Default::default() }),
            limit: 10,
        })
        .unwrap();
    assert_eq!(vsearch["items"].as_array().unwrap().len(), 1);
    let seg = &vsearch["items"][0]["matched_segment"];
    assert_eq!(seg["source"], "asr_transcript");
    assert_eq!(seg["start_ms"], 8400);
    assert_eq!(seg["end_ms"], 12600);
}

#[test]
fn watch_root_hotplug_incremental_rescan_and_safe_remove() {
    let dir = tempdir().unwrap();
    let ext_drive = dir.path().join("ext_ssd");
    let ext_detached = dir.path().join("ext_ssd_unplugged");
    fs::create_dir_all(&ext_drive).unwrap();
    let f1 = ext_drive.join("shot1.jpg");
    fs::write(&f1, b"first-photo-bytes").unwrap();

    let engine = Engine::open(dir.path().join("roots.sqlite")).unwrap();
    let lib_id = engine
        .library_create(LibraryCreateParams {
            name: "外置盘监听测试".into(),
            db_dir: dir.path().join("db").to_string_lossy().into(),
            initial_root_paths: vec![ext_drive.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    let ping = rpc(&engine, "system.ping", json!({})).result.unwrap();
    assert!(ping["db_path"].as_str().unwrap().ends_with("roots.sqlite"));
    let libs = rpc(&engine, "library.list", json!({})).result.unwrap();
    assert_eq!(libs["default_library_id"], lib_id);
    assert_eq!(libs["libraries"].as_array().unwrap().len(), 1);
    assert_eq!(libs["libraries"][0]["root_count"], 1);

    let roots = rpc(&engine, "library.list_roots", json!({ "library_id": lib_id })).result.unwrap();
    let root_id = roots["roots"][0]["root_id"].as_str().unwrap().to_string();
    assert_eq!(roots["roots"][0]["is_online"], true);
    assert_eq!(roots["roots"][0]["asset_count"], 1);

    // 1. 模拟外置盘拔出 -> 自动检测离线
    fs::rename(&ext_drive, &ext_detached).unwrap();
    let roots_off = rpc(&engine, "library.list_roots", json!({ "library_id": lib_id })).result.unwrap();
    assert_eq!(roots_off["roots"][0]["is_online"], false);

    // 2. 模拟外置盘插回并拷入一张新图 + 删掉旧图 -> 增量扫盘自动感知
    fs::rename(&ext_detached, &ext_drive).unwrap();
    let f2 = ext_drive.join("shot2.jpg");
    fs::write(&f2, b"second-newly-copied-photo").unwrap();
    fs::remove_file(&f1).unwrap();

    let rescan = rpc(&engine, "library.rescan_root", json!({ "library_id": lib_id, "root_id": root_id })).result.unwrap();
    assert_eq!(rescan["added_assets"], 1);
    assert_eq!(rescan["marked_missing"], 1);

    // 3. 移除只读监听目录绝不删除物理原图
    let rem = rpc(&engine, "library.remove_root", json!({ "library_id": lib_id, "root_id": root_id })).result.unwrap();
    assert_eq!(rem["removed_root_id"], root_id);
    assert!(f2.exists(), "removing watch root must never delete physical files");
}

#[test]
fn mounting_multiple_roots_merges_active_background_jobs_without_duplicates() {
    let dir = tempdir().unwrap();
    let root1 = dir.path().join("r1");
    let root2 = dir.path().join("r2");
    fs::create_dir_all(&root1).unwrap();
    fs::create_dir_all(&root2).unwrap();
    fs::write(root1.join("a.jpg"), b"photo-a").unwrap();
    fs::write(root2.join("b.jpg"), b"photo-b").unwrap();
    fs::write(root2.join("c.jpg"), b"photo-c").unwrap();

    let engine = Engine::open(dir.path().join("merge_jobs.sqlite")).unwrap();
    let lib_id = engine
        .library_create(LibraryCreateParams {
            name: "多目录合并任务测试".into(),
            db_dir: dir.path().join("db").to_string_lossy().into(),
            initial_root_paths: vec![root1.to_string_lossy().into(), root2.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    let status = rpc(&engine, "jobs.status", json!({ "library_id": lib_id })).result.unwrap();
    let jobs = status["jobs"].as_array().unwrap();
    for kind in ["blake3_hash", "thumbnail_gen", "ocr_extract", "ai_provenance"] {
        let matched: Vec<_> = jobs.iter().filter(|j| j["job_type"] == kind).collect();
        assert_eq!(matched.len(), 1, "expected 1 merged job row for {kind}, got {matched:?}");
        assert_eq!(matched[0]["total_items"], 3, "expected combined total=3 for {kind}");
    }
}

#[test]
fn people_review_candidates_confirm_updates_prototype_and_reject_blocks_future_suggestions() {
    let dir = tempdir().unwrap();
    let media = dir.path().join("media");
    fs::create_dir_all(&media).unwrap();
    fs::write(media.join("p1.jpg"), b"face-1").unwrap();
    fs::write(media.join("p2.jpg"), b"face-2").unwrap();
    fs::write(media.join("p3.jpg"), b"face-3").unwrap();

    let db_path = dir.path().join("review.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib_id = engine
        .library_create(LibraryCreateParams {
            name: "人物复核测试".into(),
            db_dir: dir.path().join("db").to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    let assets = rpc(&engine, "assets.list", json!({ "library_id": lib_id, "limit": 10 })).result.unwrap();
    let ids: Vec<String> = assets["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|it| it["asset_id"].as_str().unwrap().to_string())
        .collect();

    let conn = rusqlite::Connection::open(&db_path).unwrap();
    let now = "2026-12-13T10:00:00Z";
    conn.execute(
        "INSERT INTO analysis_face_identities(identity_id, library_id, display_name, embedding_json, sample_count, user_labeled, created_at, updated_at)
         VALUES('person-alice', ?1, 'Alice', '[1.0, 0.0, 0.0]', 1, 1, ?2, ?2),
               ('person-cand-1', ?1, NULL, '[0.6, 0.8, 0.0]', 1, 0, ?2, ?2),
               ('person-cand-2', ?1, NULL, '[0.5, 0.866, 0.0]', 1, 0, ?2, ?2)",
        rusqlite::params![lib_id, now],
    ).unwrap();
    conn.execute(
        "INSERT INTO analysis_face_observations(asset_id, face_ordinal, library_id, identity_id, embedding_json, bbox_json, confidence, created_at)
         VALUES(?1, 0, ?4, 'person-alice', '[1.0, 0.0, 0.0]', '{}', 0.99, ?5),
               (?2, 0, ?4, 'person-cand-1', '[0.6, 0.8, 0.0]', '{}', 0.95, ?5),
               (?3, 0, ?4, 'person-cand-2', '[0.5, 0.866, 0.0]', '{}', 0.94, ?5)",
        rusqlite::params![ids[0], ids[1], ids[2], lib_id, now],
    ).unwrap();

    let cands = rpc(&engine, "people.review_candidates", json!({ "library_id": lib_id, "person_id": "person-alice", "limit": 10 })).result.unwrap();
    assert_eq!(cands["candidates"].as_array().unwrap().len(), 2);

    // 确认 cand-1 -> 归入 person-alice 并更新样本数与原型向量
    let conf = rpc(&engine, "people.review_decision", json!({
        "library_id": lib_id, "person_id": "person-alice", "asset_id": ids[1], "face_ordinal": 0, "decision": "confirm"
    })).result.unwrap();
    assert_eq!(conf["prototype_updated"], true);
    assert_eq!(conf["updated_sample_count"], 2);

    // 否决 cand-2 -> 写入负样本排斥表，后续不再推荐
    let rej = rpc(&engine, "people.review_decision", json!({
        "library_id": lib_id, "person_id": "person-alice", "asset_id": ids[2], "face_ordinal": 0, "decision": "reject"
    })).result.unwrap();
    assert_eq!(rej["decision"], "reject");

    let cands_after = rpc(&engine, "people.review_candidates", json!({ "library_id": lib_id, "person_id": "person-alice", "limit": 10 })).result.unwrap();
    assert_eq!(cands_after["candidates"].as_array().unwrap().len(), 0);
}
