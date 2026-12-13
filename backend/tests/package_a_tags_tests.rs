use potags_core::{
    models::{
        AssetsDetailParams, AssetsListParams, LibraryCreateParams, SearchFilters, SearchQueryParams,
        SetPolicyParams,
    },
    personal_search::{encode_vec, PROTOTYPE_MODEL},
    semantic_tags::bilingual_summary_from_labels,
    Engine,
};
use rusqlite::{params, Connection};
use serde_json::json;
use std::path::Path;
use tempfile::tempdir;

fn make_unit_vec(seed: [f32; 4]) -> Vec<f32> {
    let mut v = vec![0.0f32; 768];
    for (i, &s) in seed.iter().enumerate() {
        v[i] = s;
    }
    let norm = v.iter().map(|x| x * x).sum::<f32>().sqrt();
    v.iter_mut().for_each(|x| *x /= norm);
    v
}

#[test]
fn user_tags_personal_prototype_learning_and_negative_feedback_loop() {
    let dir = tempdir().unwrap();
    let media = dir.path().join("media");
    std::fs::create_dir_all(&media).unwrap();
    std::fs::write(media.join("img_001.jpg"), b"bike-photo-1").unwrap();
    std::fs::write(media.join("img_002.jpg"), b"bike-photo-2").unwrap();
    std::fs::write(media.join("img_003.jpg"), b"cat-photo-3").unwrap();

    let db_path = dir.path().join("proto.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib = engine
        .library_create(LibraryCreateParams {
            name: "个人原型测试库".into(),
            db_dir: dir.path().join("db").to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })
        .unwrap();
    let lib_id = lib["library_id"].as_str().unwrap().to_string();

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
    let mut by_name = std::collections::HashMap::new();
    for item in listed["items"].as_array().unwrap() {
        by_name.insert(
            item["primary_filename"].as_str().unwrap().to_string(),
            item["asset_id"].as_str().unwrap().to_string(),
        );
    }
    let a1 = by_name["img_001.jpg"].clone();
    let a2 = by_name["img_002.jpg"].clone();
    let a3 = by_name["img_003.jpg"].clone();

    // 注入冻结 SigLIP2 风格归一化向量：a1 与 a2 视觉高度相似，a3 完全正交
    let v1 = make_unit_vec([0.96, 0.25, 0.05, 0.0]);
    let v2 = make_unit_vec([0.92, 0.35, 0.12, 0.0]);
    let v3 = make_unit_vec([0.0, 0.0, 0.1, 0.99]);
    {
        let conn = Connection::open(&db_path).unwrap();
        let now = "2026-12-13T14:30:00Z";
        for (aid, v) in [(&a1, &v1), (&a2, &v2), (&a3, &v3)] {
            conn.execute(
                "INSERT INTO analysis_semantic_vectors(asset_id, library_id, model_name, dim, vector_blob, updated_at)
                 VALUES(?1, ?2, ?3, 768, ?4, ?5)",
                params![aid, lib_id, PROTOTYPE_MODEL, encode_vec(v), now],
            )
            .unwrap();
        }
    }

    // 1. 用户只手动给 img_001 贴上「我的公路车」标签与备注
    let added = engine
        .upsert_signal(json!({
            "asset_id": a1,
            "signal_type": "exif_extended",
            "extractor_name": "user_tags",
            "extractor_version": "1",
            "payload_json": {
                "action": "add",
                "tags": ["我的公路车"],
                "note": "周末江边夜骑"
            }
        }))
        .unwrap();

    let protos = added["user_tags"]["prototypes"].as_array().unwrap();
    assert_eq!(protos.len(), 1);
    assert_eq!(protos[0]["tag"], "我的公路车");
    assert_eq!(protos[0]["pos_count"], 1);
    assert_eq!(protos[0]["ready"], true);

    // 个人原型应自动发现未标注但视觉相似的 img_002，且不误召 img_003
    let suggested = protos[0]["suggested_matches"].as_array().unwrap();
    assert_eq!(suggested.len(), 1, "should suggest visually similar img_002");
    assert_eq!(suggested[0]["asset_id"], a2);

    // 2. 搜索「我的公路车」：img_001（显式标注）排第 1，img_002（未标注但被个人原型召回）也应自动命中
    let found = engine
        .search(SearchQueryParams {
            library_id: lib_id.clone(),
            query: "我的公路车".into(),
            filters: Some(SearchFilters::default()),
            limit: 10,
        })
        .unwrap();
    let hit_ids: Vec<&str> = found["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|i| i["asset_id"].as_str().unwrap())
        .collect();
    assert!(hit_ids.contains(&a1.as_str()), "explicitly tagged asset must hit");
    assert!(hit_ids.contains(&a2.as_str()), "similar untagged asset must be recalled by personal prototype");
    assert!(!hit_ids.contains(&a3.as_str()), "unrelated asset must not hit");

    // 3. 搜索用户备注「江边夜骑」应直接命中 img_001
    let note_hit = engine
        .search(SearchQueryParams {
            library_id: lib_id.clone(),
            query: "江边夜骑".into(),
            filters: Some(SearchFilters::default()),
            limit: 10,
        })
        .unwrap();
    assert_eq!(note_hit["items"].as_array().unwrap().len(), 1);
    assert_eq!(note_hit["items"][0]["asset_id"], a1);

    // 4. 用户对 img_002 点一次「否决（reject）」，纠错应立即生效：再搜「我的公路车」不再出现 img_002
    let rejected = engine
        .upsert_signal(json!({
            "asset_id": a2,
            "signal_type": "exif_extended",
            "extractor_name": "user_tags",
            "extractor_version": "1",
            "payload_json": {
                "action": "reject",
                "tags": ["我的公路车"]
            }
        }))
        .unwrap();
    assert_eq!(rejected["user_tags"]["prototypes"][0]["neg_count"], 1);

    let after_reject = engine
        .search(SearchQueryParams {
            library_id: lib_id.clone(),
            query: "我的公路车".into(),
            filters: Some(SearchFilters::default()),
            limit: 10,
        })
        .unwrap();
    let ids_after: Vec<&str> = after_reject["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|i| i["asset_id"].as_str().unwrap())
        .collect();
    assert!(ids_after.contains(&a1.as_str()));
    assert!(!ids_after.contains(&a2.as_str()), "rejected asset must be suppressed immediately");

    // 5. assets.detail 应展示完整的 user_tags 信号（包含 tags / rejected_tags / note）
    let detail = engine.asset_detail(AssetsDetailParams { asset_id: a1.clone() }).unwrap();
    let user_sig = detail["signals"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["extractor_name"] == "user_tags")
        .expect("user_tags signal missing");
    assert_eq!(user_sig["payload_json"]["note"], "周末江边夜骑");
    assert_eq!(user_sig["payload_json"]["tags"][0], "我的公路车");

    // 6. COCO 双语映射验证
    let bi = bilingual_summary_from_labels(&["bicycle", "cat"]);
    assert!(bi.contains("单车") && bi.contains("骑行") && bi.contains("猫咪"));
}

#[cfg(target_os = "macos")]
#[test]
fn real_siglip2_zero_shot_auto_tags_on_real_media() {
    if !potags_core::siglip2::vision_available() || !potags_core::siglip2::text_available() {
        return;
    }
    let sample_dir = Path::new("/Volumes/ZHUOLIN/Project/POTags/POTags-v2/test-media/from-ext-downloads");
    if !sample_dir.is_dir() {
        return;
    }
    let mut picked = Vec::new();
    for entry in std::fs::read_dir(sample_dir).unwrap().flatten() {
        let p = entry.path();
        if matches!(
            p.extension().and_then(|e| e.to_str()).map(|s| s.to_ascii_lowercase()).as_deref(),
            Some("jpg" | "jpeg" | "png" | "heic")
        ) {
            picked.push(p);
            if picked.len() >= 5 {
                break;
            }
        }
    }
    if picked.is_empty() {
        return;
    }

    let stage = tempdir().unwrap();
    let media = stage.path().join("media");
    std::fs::create_dir_all(&media).unwrap();
    for p in &picked {
        std::fs::copy(p, media.join(p.file_name().unwrap())).unwrap();
    }

    let db_path = stage.path().join("auto_tags.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib = engine
        .library_create(LibraryCreateParams {
            name: "真实自动标签测试".into(),
            db_dir: stage.path().join("db").to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })
        .unwrap();
    let lib_id = lib["library_id"].as_str().unwrap().to_string();
    engine
        .set_policy(SetPolicyParams {
            library_id: lib_id.clone(),
            policy: "immediate".into(),
        })
        .unwrap();

    for _ in 0..8 {
        if engine.run_scheduler_background_tick().unwrap() == 0 {
            break;
        }
    }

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
    let mut auto_tag_signals = 0usize;
    let mut sample_tag: Option<String> = None;
    for item in listed["items"].as_array().unwrap() {
        let aid = item["asset_id"].as_str().unwrap().to_string();
        let detail = engine.asset_detail(AssetsDetailParams { asset_id: aid }).unwrap();
        if let Some(sig) = detail["signals"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["extractor_name"] == "potags_auto_tags")
        {
            auto_tag_signals += 1;
            if sample_tag.is_none() {
                if let Some(t) = sig["payload_json"]["tags"]
                    .as_array()
                    .and_then(|a| a.first())
                    .and_then(|t| t["tag"].as_str())
                {
                    sample_tag = Some(t.to_string());
                }
            }
        }
    }
    assert_eq!(auto_tag_signals, picked.len(), "every real photo should have potags_auto_tags");

    let lexicon_count: i64 = Connection::open(&db_path)
        .unwrap()
        .query_row("SELECT COUNT(*) FROM analysis_tag_lexicon", [], |r| r.get(0))
        .unwrap();
    assert_eq!(
        lexicon_count as usize,
        potags_core::semantic_tags::ZERO_SHOT_LEXICON.len(),
        "all zero-shot lexicon prompts should be cached in SQLite"
    );

    if let Some(tag) = sample_tag {
        let res = engine
            .search(SearchQueryParams {
                library_id: lib_id,
                query: tag.clone(),
                filters: Some(SearchFilters::default()),
                limit: 10,
            })
            .unwrap();
        assert!(
            !res["items"].as_array().unwrap().is_empty(),
            "searching generated Chinese auto-tag '{tag}' should hit"
        );
    }
}
