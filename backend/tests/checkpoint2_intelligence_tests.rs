use image::{Rgb, RgbImage};
use potags_core::{models::*, Engine};
use rusqlite::Connection;
use serde_json::json;
use std::fs;
use tempfile::tempdir;

fn make_checker(seed_offset: u32, patch_corner: bool) -> RgbImage {
    let mut img = RgbImage::new(320, 320);
    for (x, y, p) in img.enumerate_pixels_mut() {
        // 混合大尺度光照梯度 + 中高频结构，确保真实图像级的 DCT 信息熵与高拉普拉斯锐度
        let grad = ((x * 160) / 320 + (y * 100) / 320).min(200) as i32;
        let stripe = if ((x + seed_offset) / 6 + (y + seed_offset) / 8) % 2 == 0 {
            85
        } else {
            -85
        };
        let circle = if (x as i32 - 190).pow(2) + (y as i32 - 130).pow(2) < 60 * 60 {
            70
        } else {
            0
        };
        let r = (grad + stripe + circle).clamp(10, 245) as u8;
        let g = (grad - stripe / 2 + circle / 2).clamp(10, 245) as u8;
        let b = (240 - grad / 2 + stripe).clamp(10, 245) as u8;
        *p = Rgb([r, g, b]);
    }
    if patch_corner {
        for y in 0..14 {
            for x in 0..14 {
                img.put_pixel(x, y, Rgb([140, 140, 140]));
            }
        }
    }
    img
}

#[test]
fn duplicate_near_dup_blurry_detection_and_reanalyze_flow() {
    let dir = tempdir().unwrap();
    let media = dir.path().join("media");
    fs::create_dir_all(&media).unwrap();

    // 2 near-duplicate sharp photos + 1 blurry flat photo
    make_checker(0, false).save(media.join("shot_a.png")).unwrap();
    make_checker(0, true).save(media.join("shot_b.png")).unwrap();
    RgbImage::from_pixel(320, 320, Rgb([125, 125, 125]))
        .save(media.join("blurry_shot.png"))
        .unwrap();

    let db_path = dir.path().join("intel.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib = engine
        .library_create(LibraryCreateParams {
            name: "Intel".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    for _ in 0..8 {
        if engine.run_scheduler_once().unwrap() == 0 {
            break;
        }
    }

    // Verify smart-blurry catches blurry_shot.png
    let blurry = engine
        .assets_list(AssetsListParams {
            library_id: lib.clone(),
            album_id: Some("smart-blurry".into()),
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 20,
        })
        .unwrap();
    assert_eq!(blurry["total_count"], 1);
    assert_eq!(blurry["items"][0]["primary_filename"], "blurry_shot.png");

    // Verify smart-duplicates catches BOTH near-duplicate shots with 1 recommended_keep
    let dups = engine
        .assets_list(AssetsListParams {
            library_id: lib.clone(),
            album_id: Some("smart-duplicates".into()),
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 20,
        })
        .unwrap();
    assert_eq!(dups["total_count"], 2);
    let mut groups = std::collections::HashSet::new();
    let mut keep_count = 0usize;
    for item in dups["items"].as_array().unwrap() {
        let aid = item["asset_id"].as_str().unwrap().to_string();
        let detail = engine.asset_detail(AssetsDetailParams { asset_id: aid }).unwrap();
        let phash = detail["signals"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["signal_type"] == "phash")
            .expect("phash signal present");
        groups.insert(phash["payload_json"]["group_id"].as_str().unwrap().to_string());
        if phash["payload_json"]["recommended_keep"] == true {
            keep_count += 1;
        }
    }
    assert_eq!(groups.len(), 1, "both near duplicates must share one group_id");
    assert_eq!(keep_count, 1, "exactly one photo should be marked recommended_keep");

    // Verify explicit reanalyze resets capability state and re-runs cleanly
    let one_id = blurry["items"][0]["asset_id"].as_str().unwrap().to_string();
    engine
        .upsert_signal(json!({
            "asset_id": one_id,
            "signal_type": "quality_score",
            "extractor_name": "potags_reanalyze",
            "extractor_version": "1",
            "payload_json": {"capabilities": ["quality_dedup"]}
        }))
        .unwrap();
    let processed = engine.run_scheduler_once().unwrap();
    assert!(processed >= 1, "reanalyze must re-run cleared capability");
}

#[test]
fn fuzzy_search_handles_typos_and_cjk_slip() {
    let dir = tempdir().unwrap();
    let media = dir.path().join("media");
    fs::create_dir_all(&media).unwrap();
    fs::write(media.join("20260818_iPhone17_Beach.jpg"), b"stub").unwrap();

    let db_path = dir.path().join("fuzzy.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib = engine
        .library_create(LibraryCreateParams {
            name: "Fuzzy".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    let aid = engine
        .assets_list(AssetsListParams {
            library_id: lib.clone(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 10,
        })
        .unwrap()["items"][0]["asset_id"]
        .as_str()
        .unwrap()
        .to_string();

    engine
        .upsert_signal(json!({
            "asset_id": aid,
            "signal_type": "ocr_text",
            "extractor_name": "apple_vision",
            "extractor_version": "1",
            "text_summary": "厦门环岛路海边木栈道咖啡馆",
            "payload_json": {}
        }))
        .unwrap();

    // English typo: "iPhon17" -> matches "20260818_iPhone17_Beach.jpg"
    let typo_en = engine
        .search(SearchQueryParams {
            library_id: lib.clone(),
            query: "iPhon17".into(),
            filters: None,
            limit: 10,
        })
        .unwrap();
    assert_eq!(typo_en["total_matched"], 1);

    // Chinese single-char typo: "木战道" -> fuzzy matches "木栈道" (Levenshtein 1/3 -> 0.67? Wait: 4-char "海边木战道" -> 4/5 = 0.80 >= 0.78!)
    let typo_zh = engine
        .search(SearchQueryParams {
            library_id: lib,
            query: "海边木战道".into(),
            filters: None,
            limit: 10,
        })
        .unwrap();
    assert_eq!(typo_zh["total_matched"], 1);
}

#[cfg(target_os = "macos")]
#[test]
fn siglip2_semantic_search_and_ttl_unload_on_real_weights() {
    if !potags_core::siglip2::vision_available() || !potags_core::siglip2::text_available() {
        return;
    }
    let dir = tempdir().unwrap();
    let media = dir.path().join("media");
    fs::create_dir_all(&media).unwrap();

    let src_root = std::path::Path::new("/Volumes/ZHUOLIN/Project/POTags/POTags-v2/test-media");
    let bike = src_root.join("from-local-downloads/IMG_0067.HEIC");
    let screenshot = src_root.join("from-ext-downloads/IMG_3700.PNG");
    if !bike.is_file() || !screenshot.is_file() {
        return;
    }
    fs::copy(&bike, media.join("photo_a.heic")).unwrap();
    fs::copy(&screenshot, media.join("photo_b.png")).unwrap();

    let db_path = dir.path().join("sem.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib = engine
        .library_create(LibraryCreateParams {
            name: "Semantic".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    for _ in 0..8 {
        if engine.run_scheduler_once().unwrap() == 0 {
            break;
        }
    }

    // Confirm 768-dim binary vectors persisted in analysis_semantic_vectors
    let conn = Connection::open(&db_path).unwrap();
    let vec_cnt: i64 = conn
        .query_row(
            "SELECT COUNT(*) FROM analysis_semantic_vectors WHERE dim = 768 AND length(vector_blob) = 3072",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(vec_cnt, 2, "both real photos must have 768-dim f32 semantic vectors");

    // Semantic natural-language search (neither filename contains 'bicycle' or '自行车'!)
    let res = engine
        .search(SearchQueryParams {
            library_id: lib,
            query: "a person riding a bicycle outdoors".into(),
            filters: None,
            limit: 5,
        })
        .unwrap();
    let items = res["items"].as_array().unwrap();
    assert!(!items.is_empty(), "SigLIP2 semantic search must recall matching photo");
    assert_eq!(
        items[0]["primary_filename"], "photo_a.heic",
        "bicycle photo must rank #1 for natural-language semantic query"
    );

    // Confirm TTL idle unload releases loaded sessions cleanly
    let unloaded = potags_core::model_lifecycle::unload_idle_models(std::time::Duration::ZERO);
    assert!(unloaded >= 2, "expected vision + text + onnx sessions unloaded, got {unloaded}");
}
