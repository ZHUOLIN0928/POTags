//! Deterministic synthetic inputs for photo recommendations. Originals are never needed.
use potags_core::{
    db::Database,
    media_quality::{persist_fingerprint_and_cluster, MediaFingerprint},
    rpc::dispatch_line,
    Engine,
};
use rusqlite::params;
use serde_json::{json, Value};
use std::fs;

fn fixture() -> Database {
    let db = Database::memory().unwrap();
    db.insert_library("library", "Library").unwrap();
    db.insert_root("root", "library", "Photos", "/synthetic", false)
        .unwrap();
    db
}

fn add_asset(db: &Database, id: &str, content: &str) {
    db.conn.execute(
        "INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename,
            imported_at, width, height, updated_at) VALUES (?1,'library','photo',?1,'now',4000,3000,'now')",
        [id],
    ).unwrap();
    add_primary(db, id, id, content, "verified");
}

fn add_primary(db: &Database, id: &str, file: &str, content: &str, state: &str) {
    let digest = blake3::hash(content.as_bytes()).to_hex().to_string();
    db.conn.execute(
        "INSERT INTO file_instances(file_id, asset_id, watch_root_id, rel_path, role, mime_type,
            byte_size, mtime_ns, quick_hash, blake3_hash, hash_state, created_at)
         VALUES (?1,?2,'root',?1,'primary','image/jpeg',100,1,'quick',?3,?4,'now')",
        params![file, id, digest, state],
    ).unwrap();
}

fn index(db: &mut Database, id: &str, sharpness: f32, exposure: f32, blurry: bool) {
    let tx = db.tx().unwrap();
    let fp = MediaFingerprint {
        phash_u64: 0x5a5a5a5a5a5a5a5a,
        dhash_u64: 0x3c3c3c3c3c3c3c3c,
        sharpness_score: sharpness,
        exposure_score: exposure,
        aesthetic_score: None,
        is_utility: false,
        overall_score: 0.8,
        is_blurry: blurry,
        is_low_quality: blurry,
        blur_reason: if blurry { "motion_or_defocus" } else { "none" },
    };
    persist_fingerprint_and_cluster(&tx, "library", id, &fp, "now").unwrap();
    tx.commit().unwrap();
}

fn signal(db: &Database, id: &str) -> Value {
    let raw: String = db
        .conn
        .query_row(
            "SELECT payload_json FROM asset_signals WHERE asset_id=?1 AND signal_type='phash'",
            [id],
            |r| r.get(0),
        )
        .unwrap();
    serde_json::from_str(&raw).unwrap()
}

#[test]
fn mixed_group_does_not_inherit_exact_from_one_verified_pair() {
    let mut db = fixture();
    for id in ["a", "b"] {
        add_asset(&db, id, "same");
        index(&mut db, id, 200.0, 0.6, false);
    }
    assert_eq!(signal(&db, "a")["duplicate_kind"], "exact");
    assert_eq!(signal(&db, "b")["match_basis"], "verified_primary_blake3");
    add_asset(&db, "c", "different");
    index(&mut db, "c", 200.0, 0.9, false);
    for id in ["a", "b", "c"] {
        let result = signal(&db, id);
        assert_eq!(result["duplicate_kind"], "near");
        assert_eq!(result["match_basis"], "visual");
        assert_eq!(result["group_size"], 3);
        assert_eq!(result["recommended_keep"], id == "c");
    }
    assert_eq!(signal(&db, "c")["keep_reason"], "曝光评分最高");
    assert!(signal(&db, "a")["keep_reason"].is_null());
}

#[test]
fn tied_picks_are_stable_and_a_blurry_high_resolution_photo_does_not_win() {
    for order in [["z", "b", "a"], ["a", "b", "z"]] {
        let mut db = fixture();
        for id in order {
            add_asset(&db, id, id);
            if id == "z" {
                db.conn
                    .execute(
                        "UPDATE logical_assets SET width=8000 WHERE asset_id='z'",
                        [],
                    )
                    .unwrap();
            }
            index(
                &mut db,
                id,
                if id == "z" { 120.0 } else { 150.0 },
                0.9,
                id == "z",
            );
        }
        for id in order {
            assert_eq!(signal(&db, id)["recommended_keep"], id == "a");
        }
        assert_eq!(
            signal(&db, "a")["keep_reason"],
            "综合评分并列，建议对比细节"
        );
    }
}

#[test]
fn multiple_paths_alone_are_not_proof_of_a_second_verified_copy() {
    for (state, bytes, expected) in [
        ("pending", "same", false),
        ("missing", "same", false),
        ("verified", "different", false),
        ("verified", "same", true),
    ] {
        let mut db = fixture();
        add_asset(&db, "a", "same");
        add_primary(&db, "a", "copy", bytes, state);
        index(&mut db, "a", 100.0, 0.9, false);
        assert_eq!(signal(&db, "a")["is_duplicate"], expected);
    }
}

fn rpc(engine: &Engine, method: &str, params: Value) -> Value {
    let line = json!({"jsonrpc":"2.0", "id":1, "method":method, "params":params}).to_string();
    let response = dispatch_line(engine, &line);
    assert!(response.error.is_none(), "{:?}", response.error);
    response.result.unwrap()
}

#[test]
fn duplicate_page_contains_only_review_fields_for_visible_members_and_leaves_originals_alone() {
    let tmp = tempfile::tempdir().unwrap();
    let media = tmp.path().join("media");
    fs::create_dir(&media).unwrap();
    let mut originals = vec![];
    // Same image content, distinct complete file digests. No fixture files or models required.
    for i in 0..3 {
        let path = media.join(format!("test-{i}.png"));
        let mut picture = image::RgbImage::from_fn(160, 160, |x, y| {
            let zone = if (x as i32 - 115).pow(2) + (y as i32 - 45).pow(2) < 30 * 30 {
                150
            } else {
                0
            };
            let block = ((x / 25 + y / 16) % 2) * 70;
            image::Rgb([
                (x / 2 + zone) as u8,
                (block + y) as u8,
                (x / 3 + block + 40) as u8,
            ])
        });
        picture.put_pixel(0, 0, image::Rgb([i, 0, 0]));
        picture.save(&path).unwrap();
        originals.push((path.clone(), fs::read(&path).unwrap()));
    }
    let db_path = tmp.path().join("photos.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib = rpc(
        &engine,
        "library.create",
        json!({
            "name": "Shots", "db_dir":tmp.path(), "initial_root_paths":[media]
        }),
    )["library_id"]
        .as_str()
        .unwrap()
        .to_owned();
    engine.run_hash_batch(&lib, 10).unwrap();
    let db = Database::open(&db_path).unwrap();
    let ids: Vec<String> = db
        .conn
        .prepare("SELECT asset_id FROM logical_assets ORDER BY asset_id")
        .unwrap()
        .query_map([], |r| r.get(0))
        .unwrap()
        .collect::<Result<_, _>>()
        .unwrap();
    assert_eq!(ids.len(), 3);
    for _ in 0..8 {
        if engine.run_scheduler_once().unwrap() == 0 {
            break;
        }
    }
    let page = rpc(
        &engine,
        "assets.list",
        json!({"library_id":lib,"album_id":"smart-duplicates"}),
    );
    assert_eq!(page["total_count"], 3, "{page}");
    let items = page["items"].as_array().unwrap();
    assert_eq!(
        items
            .iter()
            .filter(|item| item["signals"][0]["payload_json"]["recommended_keep"] == true)
            .count(),
        1
    );
    assert!(items
        .iter()
        .all(|item| item["signals"][0]["payload_json"]["group_size"] == 3));
    for item in items {
        let payload = &item["signals"][0]["payload_json"];
        assert_eq!(payload["duplicate_kind"], "near");
        assert_eq!(payload["match_basis"], "visual");
        assert!(payload.get("phash_hex").is_none() && payload.get("dhash_hex").is_none());
    }
    let partial = rpc(
        &engine,
        "assets.list",
        json!({"library_id":lib,"album_id":"smart-duplicates","limit":2}),
    );
    assert_eq!(partial["total_count"], 3);
    assert_eq!(partial["items"].as_array().unwrap().len(), 2);
    assert!(partial["items"][0]["signals"][0]["payload_json"]
        .get("recommended_keep")
        .is_none());
    db.conn
        .execute(
            "UPDATE logical_assets SET vault_state='encrypted_vault' WHERE asset_id=?1",
            [&ids[2]],
        )
        .unwrap();
    let after_vault = rpc(
        &engine,
        "assets.list",
        json!({"library_id":lib,"album_id":"smart-duplicates"}),
    );
    assert_eq!(after_vault["total_count"], 2);
    assert!(after_vault["items"]
        .as_array()
        .unwrap()
        .iter()
        .all(|i| i["signals"][0]["payload_json"].get("group_size").is_none()));
    let mut fetched = Vec::new();
    for page in 0..2 {
        let result = rpc(
            &engine,
            "assets.list",
            json!({
                "library_id":lib, "album_id":"smart-duplicates", "limit":1, "cursor":page.to_string()
            }),
        );
        assert_eq!(result["total_count"], 2);
        assert_eq!(result["items"].as_array().unwrap().len(), 1);
        let item = &result["items"][0];
        let signals = item["signals"].as_array().unwrap();
        assert_eq!(signals.len(), 1);
        assert_eq!(signals[0]["signal_type"], "phash");
        let payload = &signals[0]["payload_json"];
        assert_eq!(payload["is_duplicate"], true);
        assert!(payload["group_id"].is_string());
        assert!(payload.get("group_size").is_none() && payload.get("keep_reason").is_none());
        assert!(payload.get("recommended_keep").is_none());
        assert!(payload.get("phash_hex").is_none() && payload.get("dhash_hex").is_none());
        fetched.push(item["asset_id"].as_str().unwrap().to_owned());
    }
    fetched.sort();
    assert_eq!(fetched, ids[..2]);
    let all = rpc(&engine, "assets.list", json!({"library_id":lib}));
    assert!(all["items"][0].get("signals").is_none());
    for (path, bytes) in originals {
        assert_eq!(fs::read(path).unwrap(), bytes);
    }
}
