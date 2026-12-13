use potags_core::{
    db::Database,
    job_checkpoints::{load_checkpoint, save_checkpoint, ScanCheckpointCursor},
    models::{JobsParams, LibraryCreateParams, SearchQueryParams},
    search_ranking::{adaptive_semantic_floor, build_safe_fts_query, classify_query_intent, QueryIntent},
    Engine,
};
use rusqlite::{params, Connection};
use serde_json::json;
use std::fs;
use tempfile::tempdir;

#[cfg(target_os = "macos")]
#[test]
fn face_batch_unassign_negative_feedback_review_reject_and_person_search() -> anyhow::Result<()> {
    let dir = tempdir()?;
    let db_path = dir.path().join("face_v2.sqlite");
    let engine = Engine::open(&db_path)?;

    let (person_a, asset_2) = {
        let mut conn = Connection::open(&db_path)?;
        conn.pragma_update(None, "foreign_keys", "ON")?;
        let now = Database::now();
        conn.execute(
            "INSERT INTO libraries(library_id, name, is_primary, created_at, updated_at)
             VALUES('lib-face-v2', '人脸增强库', 1, ?1, ?1)",
            [&now],
        )?;
        for (aid, fname, cam) in [
            ("a-1", "IMG_1001.JPG", "Sony A7M4"),
            ("a-2", "IMG_1002.JPG", "Sony A7M4"),
            ("a-3", "IMG_1003.JPG", "iPhone 17 Pro"),
            ("a-4", "IMG_1004.JPG", "iPhone 17 Pro"),
            ("a-5", "IMG_1005.JPG", "Leica Q3"),
        ] {
            conn.execute(
                "INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename, camera_model, imported_at, updated_at)
                 VALUES(?1, 'lib-face-v2', 'photo', ?2, ?3, ?4, ?4)",
                params![aid, fname, cam, now],
            )?;
            conn.execute(
                "INSERT INTO fts_asset_search(asset_id, primary_filename, location_label, ocr_text, ai_provenance_text, tags_text)
                 VALUES(?1, ?2, '', '', '', ?3)",
                params![
                    aid,
                    potags_core::text_index::tokenize(fname),
                    potags_core::text_index::tokenize(cam)
                ],
            )?;
        }

        let mk = |v: Vec<f32>, q: f32| potags_core::onnx_analysis::FaceEmbedding {
            confidence: 0.96,
            x: 0.1,
            y: 0.1,
            width: 0.2,
            height: 0.2,
            embedding: v,
            quality_score: q,
        };
        let tx = conn.transaction()?;
        let pa = potags_core::faces::assign_face_identity(&tx, "lib-face-v2", "a-1", 0, &mk(vec![1.0, 0.0, 0.0, 0.0], 0.92))?;
        let pa2 = potags_core::faces::assign_face_identity(&tx, "lib-face-v2", "a-2", 0, &mk(vec![0.99, 0.14, 0.0, 0.0], 0.90))?;
        assert_eq!(pa, pa2);
        let imp1 = potags_core::faces::assign_face_identity(&tx, "lib-face-v2", "a-3", 0, &mk(vec![0.42, 0.0, 0.907, 0.0], 0.88))?;
        let imp2 = potags_core::faces::assign_face_identity(&tx, "lib-face-v2", "a-4", 0, &mk(vec![0.40, 0.0, 0.916, 0.0], 0.86))?;
        assert_ne!(imp1, pa);
        assert_eq!(imp1, imp2);
        let _review_cand = potags_core::faces::assign_face_identity(&tx, "lib-face-v2", "a-5", 0, &mk(vec![0.42, 0.0, 0.0, 0.91], 0.85))?;
        tx.commit()?;
        (pa, "a-2".to_string())
    };

    // 1. people.update("rename") 修复验证 + 自动同步到 FTS5，使搜索人名在 fast 阶段毫秒级命中（WAL 读连接实测）
    let renamed = engine.people_update(json!({
        "action": "rename",
        "person_id": person_a,
        "name": "陈小明"
    }))?;
    assert_eq!(renamed["name"], "陈小明");

    let fast_person_search = engine.search_with_phase(
        SearchQueryParams {
            library_id: "lib-face-v2".into(),
            query: "陈小明".into(),
            filters: None,
            limit: 20,
        },
        "fast",
    )?;
    assert_eq!(fast_person_search["search_stage"], "fast");
    assert_eq!(fast_person_search["total_matched"], 2);
    let first_channels = fast_person_search["items"][0]["match_meta"]["channels"]
        .as_array()
        .unwrap();
    assert!(first_channels.iter().any(|c| c == "person" || c == "fts"));

    // 2. 把 a-3 / a-4 强行放入陈小明后，调用 batch_unassign 一次性移出并校验：
    //    - 两条高度相似的错脸被聚为 1 个新簇（而非 2 个孤立单张簇）
    //    - 陈小明的负样本权重更新
    for aid in ["a-3", "a-4"] {
        engine.upsert_signal(json!({
            "asset_id": aid,
            "signal_type": "face_summary",
            "extractor_name": "user_identity_label",
            "extractor_version": "1",
            "payload_json": { "action": "reassign", "face_ordinal": 0, "target_identity_id": person_a }
        }))?;
    }
    let batch_res = engine.people_update(json!({
        "library_id": "lib-face-v2",
        "person_id": person_a,
        "action": "batch_unassign",
        "items": [
            { "asset_id": "a-3", "face_ordinal": 0 },
            { "asset_id": "a-4", "face_ordinal": 0 }
        ]
    }))?;
    assert_eq!(batch_res["removed_count"], 2);
    assert_eq!(batch_res["prototype_updated"], true);
    assert_eq!(
        batch_res["created_person_ids"].as_array().unwrap().len(),
        1,
        "彼此高度相似的被移出错脸应聚合成 1 个新人物簇而非拆成 2 个碎片"
    );

    // 3. people.review_decision("reject") 同样立即更新负样本权重模型
    let dec = engine.people_review_decision(json!({
        "library_id": "lib-face-v2",
        "person_id": person_a,
        "asset_id": "a-5",
        "face_ordinal": 0,
        "decision": "reject"
    }))?;
    assert_eq!(dec["prototype_updated"], true);
    assert!(dec["negative_count"].as_i64().unwrap() >= 3);

    // 4. 搜索相机型号在 fast 阶段直接命中
    let cam_search = engine.search_with_phase(
        SearchQueryParams {
            library_id: "lib-face-v2".into(),
            query: "Sony A7M4".into(),
            filters: None,
            limit: 20,
        },
        "fast",
    )?;
    assert!(cam_search["total_matched"].as_i64().unwrap() >= 2);
    assert!(cam_search["items"]
        .as_array()
        .unwrap()
        .iter()
        .any(|item| item["asset_id"] == asset_2));
    Ok(())
}

#[test]
fn interrupted_jobs_recover_as_queued_and_single_job_pause_does_not_freeze_library() -> anyhow::Result<()> {
    let dir = tempdir()?;
    let media = dir.path().join("media");
    fs::create_dir_all(media.join("subA"))?;
    fs::create_dir_all(media.join("subB"))?;
    fs::write(media.join("subA/a.jpg"), b"\xff\xd8\xff\xe0\x00\x04a\xff\xd9")?;
    fs::write(media.join("subB/b.jpg"), b"\xff\xd8\xff\xe0\x00\x04b\xff\xd9")?;
    let db_path = dir.path().join("potags.sqlite");

    let lib_id: String = {
        let engine = Engine::open(&db_path)?;
        let created = engine.library_create(LibraryCreateParams {
            name: "断点恢复测试".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })?;
        let lid = created["library_id"].as_str().unwrap().to_string();
        let conn = Connection::open(&db_path)?;
        let now = Database::now();
        conn.execute(
            "UPDATE background_jobs SET status = 'running', processed_items = 1, total_items = 5, updated_at = ?1
             WHERE library_id = ?2 AND job_type = 'quick_scan'",
            params![now, lid],
        )?;
        let cur = ScanCheckpointCursor {
            root_id: "root-dummy".into(),
            abs_path: media.to_string_lossy().into(),
            scan_job_id: "job-dummy".into(),
            remaining_dirs: vec![media.join("subB").to_string_lossy().into()],
        };
        save_checkpoint(&conn, &lid, "quick_scan", "scanning", &serde_json::to_string(&cur)?, 1, 5)?;
        lid
    };

    // 重新打开数据库：中断的 running 任务必须恢复为 queued（严禁被假标成 completed），断点记录保持完整！
    let reopened = Engine::open(&db_path)?;
    {
        let conn = Connection::open(&db_path)?;
        let (status, processed, total): (String, i64, i64) = conn.query_row(
            "SELECT status, processed_items, total_items FROM background_jobs WHERE library_id = ?1 AND job_type = 'quick_scan'",
            [&lib_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )?;
        assert_eq!(status, "queued", "中断重启后的任务绝不能被假标 completed");
        assert_eq!((processed, total), (1, 5));
        assert!(load_checkpoint(&conn, &lib_id, "quick_scan")?.is_some());

        // 仅暂停 thumbnail_gen 一项任务，不得导致 global_policy 被错标为 paused
        conn.execute(
            "UPDATE background_jobs SET status = 'paused' WHERE library_id = ?1 AND job_type = 'thumbnail_gen'",
            [&lib_id],
        )?;
    }

    let status = reopened.jobs_status(JobsParams { library_id: lib_id })?;
    assert_ne!(status["global_policy"], "paused", "暂停单个任务不应冻死整个图库全局策略");
    assert_eq!(status["checkpoints"].as_array().unwrap().len(), 1);
    Ok(())
}

#[test]
fn search_query_parser_preserves_chinese_words_and_classifies_intent() {
    let q1 = build_safe_fts_query("里约热内卢").unwrap();
    assert!(q1.contains("里 约") || q1.contains("里约"));
    let q2 = build_safe_fts_query("到达机场").unwrap();
    assert!(q2.contains("到 达") || q2.contains("到达"));

    assert_eq!(classify_query_intent("IMG_4829.JPG"), QueryIntent::ExactFilename);
    assert_eq!(classify_query_intent("Sony A7M4"), QueryIntent::StructuredMeta);
    assert_eq!(classify_query_intent("海边日落逆光剪影"), QueryIntent::NaturalSemantic);

    let floor = adaptive_semantic_floor(0.22, 0.06, 0.03);
    assert!((0.10..=0.24).contains(&floor));
}
