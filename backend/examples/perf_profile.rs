use potags_core::{
    models::{AlbumsListParams, AssetsListParams, LibraryCreateParams, SearchFilters, SearchQueryParams},
    personal_search::encode_vec,
    rpc::{dispatch, Request},
    Engine,
};
use rusqlite::{params, Connection};
use serde_json::json;
use std::{path::Path, time::Instant};
use tempfile::tempdir;

fn rss_mb() -> f64 {
    let pid = std::process::id().to_string();
    std::process::Command::new("ps")
        .args(["-o", "rss=", "-p", &pid])
        .output()
        .ok()
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .and_then(|s| s.trim().parse::<f64>().ok())
        .map(|kb| kb / 1024.0)
        .unwrap_or(0.0)
}

fn synthetic_unit_vec(seed: usize) -> Vec<f32> {
    let mut v = vec![0.0f32; 768];
    let mut x = (seed as u64).wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
    let mut sq = 0.0f32;
    for slot in &mut v {
        x = x.wrapping_mul(6364136223846793005).wrapping_add(1);
        let f = (((x >> 33) as f32) / (u32::MAX as f32)) * 2.0 - 1.0;
        *slot = f;
        sq += f * f;
    }
    let inv = 1.0 / sq.sqrt();
    for slot in &mut v {
        *slot *= inv;
    }
    v
}

fn main() -> anyhow::Result<()> {
    let n_assets = 5_000usize;
    let dir = tempdir()?;
    let db_path = dir.path().join("perf_5k.sqlite");
    let media_dir = dir.path().join("media");
    std::fs::create_dir_all(&media_dir)?;

    // Copy 20 real files if available for realistic rescan profiling
    let real_src = Path::new("/Volumes/ZHUOLIN/Project/POTags/POTags-v2/test-media/from-ext-downloads");
    let mut real_copied = 0usize;
    if real_src.is_dir() {
        for entry in std::fs::read_dir(real_src)?.flatten() {
            let p = entry.path();
            if p.is_file() && real_copied < 25 {
                let _ = std::fs::copy(&p, media_dir.join(p.file_name().unwrap()));
                real_copied += 1;
            }
        }
    }

    let engine = Engine::open(&db_path)?;
    let lib = engine.library_create(LibraryCreateParams {
        name: "5K 压测库".into(),
        db_dir: dir.path().join("db").to_string_lossy().into(),
        initial_root_paths: vec![media_dir.to_string_lossy().into()],
    })?;
    let lib_id = lib["library_id"].as_str().unwrap().to_string();

    // Seed 5,000 realistic synthetic assets + signals + FTS5 + 768-dim vectors + fingerprints
    let seed_t0 = Instant::now();
    {
        let mut conn = Connection::open(&db_path)?;
        let tx = conn.transaction()?;
        let root_id: String = tx.query_row(
            "SELECT root_id FROM watch_roots WHERE library_id = ?1 LIMIT 1",
            [&lib_id],
            |r| r.get(0),
        )?;
        let now = "2026-12-13T17:00:00Z";
        for i in 0..n_assets {
            let aid = format!("asset-perf-{i:05}");
            let fname = format!("IMG_{i:05}.JPG");
            let kind = if i % 10 == 0 { "video" } else { "photo" };
            let cap = format!("2025-{:02}-{:02}T10:{:02}:00Z", (i % 12) + 1, (i % 28) + 1, i % 60);
            let prov = match i % 5 {
                0 => "camera_original",
                1 => "ai_generated",
                _ => "unknown",
            };
            let fav = i64::from(i % 20 == 0);
            tx.execute(
                "INSERT INTO logical_assets(
                    asset_id, origin_library_id, media_kind, primary_filename, captured_at, imported_at,
                    width, height, is_favorite, rating, ai_provenance_kind, vault_state, is_deleted, updated_at
                 ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, 4032, 3024, ?7, 0, ?8, 'none', 0, ?6)",
                params![aid, lib_id, kind, fname, cap, now, fav, prov],
            )?;
            tx.execute(
                "INSERT INTO file_instances(
                    file_id, asset_id, watch_root_id, rel_path, role, mime_type, byte_size, mtime_ns, quick_hash, hash_state, created_at
                 ) VALUES(?1, ?2, ?3, ?4, 'primary', 'image/jpeg', 2048000, 1700000000, ?5, 'verified', ?6)",
                params![format!("file-perf-{i:05}"), aid, root_id, format!("sub/{fname}"), format!("qh{i:05}"), now],
            )?;
            let ocr = if i % 4 == 0 { format!("发票 金额 {i} 深圳湾 骑行 公路车") } else { String::new() };
            if !ocr.is_empty() {
                tx.execute(
                    "INSERT INTO asset_signals(signal_id, asset_id, signal_type, extractor_name, extractor_version, confidence, text_summary, payload_json, created_at, updated_at)
                     VALUES(?1, ?2, 'ocr_text', 'apple_vision', '1', 0.95, ?3, '{}', ?4, ?4)",
                    params![format!("sig-ocr-{i}"), aid, ocr, now],
                )?;
            }
            let is_blurry = i64::from(i % 25 == 0);
            let is_dup = i64::from(i % 30 == 0);
            tx.execute(
                "INSERT INTO analysis_media_fingerprints(asset_id, library_id, phash_u64, dhash_u64, sharpness_score, exposure_score, is_blurry, dup_group_id, dup_kind, updated_at)
                 VALUES(?1, ?2, ?3, ?3, ?4, 0.5, ?5, ?6, ?7, ?8)",
                params![
                    aid, lib_id, i as i64, if is_blurry == 1 { 15.0 } else { 420.0 }, is_blurry,
                    (is_dup == 1).then(|| format!("dup-{}", i / 60)), (is_dup == 1).then_some("near_duplicate"), now
                ],
            )?;
            tx.execute(
                "INSERT INTO asset_signals(signal_id, asset_id, signal_type, extractor_name, extractor_version, confidence, text_summary, payload_json, created_at, updated_at)
                 VALUES(?1, ?2, 'quality_score', 'potags_quality', '1', 0.9, 'q', ?3, ?4, ?4)",
                params![format!("sig-q-{i}"), aid, json!({"is_blurry": is_blurry == 1}).to_string(), now],
            )?;
            tx.execute(
                "INSERT INTO asset_signals(signal_id, asset_id, signal_type, extractor_name, extractor_version, confidence, text_summary, payload_json, created_at, updated_at)
                 VALUES(?1, ?2, 'phash', 'potags_dedup', '1', 1.0, 'p', ?3, ?4, ?4)",
                params![format!("sig-d-{i}"), aid, json!({"is_duplicate": is_dup == 1}).to_string(), now],
            )?;
            if i % 15 == 0 {
                tx.execute(
                    "INSERT INTO asset_signals(signal_id, asset_id, signal_type, extractor_name, extractor_version, confidence, text_summary, payload_json, created_at, updated_at)
                     VALUES(?1, ?2, 'exif_extended', 'potags_privacy_guard', '1', 0.9, '发票', ?3, ?4, ?4)",
                    params![format!("sig-pg-{i}"), aid, json!({"is_document_or_receipt": true, "suggest_vault": i % 45 == 0}).to_string(), now],
                )?;
            }
            let vec = synthetic_unit_vec(i + 1);
            tx.execute(
                "INSERT INTO analysis_semantic_vectors(asset_id, library_id, model_name, dim, vector_blob, updated_at)
                 VALUES(?1, ?2, 'siglip2_base_p16_224_int8', 768, ?3, ?4)",
                params![aid, lib_id, encode_vec(&vec), now],
            )?;
            tx.execute(
                "INSERT INTO fts_asset_search(asset_id, primary_filename, location_label, ocr_text, ai_provenance_text, tags_text)
                 VALUES(?1, ?2, '中国 广东省 深圳市', ?3, ?4, '骑行 单车 城市夜景')",
                params![aid, potags_core::text_index::tokenize(&fname), potags_core::text_index::tokenize(&ocr), prov],
            )?;
        }
        tx.commit()?;
    }
    println!("seed 5000 assets: {:.1} ms", seed_t0.elapsed().as_secs_f64() * 1000.0);

    // 1. albums.list (12 smart albums over 5,000 assets)
    let mut alb_ms = Vec::new();
    for _ in 0..10 {
        let t = Instant::now();
        let _ = engine.albums(AlbumsListParams { library_id: lib_id.clone() })?;
        alb_ms.push(t.elapsed().as_secs_f64() * 1000.0);
    }
    alb_ms.sort_by(|a, b| a.total_cmp(b));
    println!("1. albums.list (5k, median/max): {:.2} ms / {:.2} ms", alb_ms[5], alb_ms[9]);

    // 2. assets.list pagination (offset 0 and offset 2500, limit 120)
    let mut list_ms = Vec::new();
    for off in [0, 200, 1000, 2500, 4000] {
        let t = Instant::now();
        let _ = engine.assets_list(AssetsListParams {
            library_id: lib_id.clone(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: Some(off.to_string()),
            limit: 120,
        })?;
        list_ms.push(t.elapsed().as_secs_f64() * 1000.0);
    }
    list_ms.sort_by(|a, b| a.total_cmp(b));
    println!("2. assets.list page-120 (5k, median/max): {:.2} ms / {:.2} ms", list_ms[2], list_ms[4]);

    // 3. FTS5 + Hybrid search (exact Chinese hit)
    let mut fts_ms = Vec::new();
    for _ in 0..5 {
        let t = Instant::now();
        let _ = engine.search(SearchQueryParams {
            library_id: lib_id.clone(),
            query: "深圳湾 发票".into(),
            filters: Some(SearchFilters::default()),
            limit: 50,
        })?;
        fts_ms.push(t.elapsed().as_secs_f64() * 1000.0);
    }
    fts_ms.sort_by(|a, b| a.total_cmp(b));
    println!("3. search.query FTS+Hybrid warm (5k, median/max): {:.2} ms / {:.2} ms", fts_ms[2], fts_ms[4]);

    // 4. Hybrid search with 0 FTS hits (exercises fuzzy fallback + 5,000-vector SigLIP2 scan!)
    let mut sem_ms = Vec::new();
    for q in ["落日海滩冲浪", "落日海滩冲浪", "城市夜景灯光", "城市夜景灯光", "咖啡甜品下午茶"] {
        let t = Instant::now();
        let _ = engine.search(SearchQueryParams {
            library_id: lib_id.clone(),
            query: q.into(),
            filters: Some(SearchFilters::default()),
            limit: 50,
        })?;
        sem_ms.push(t.elapsed().as_secs_f64() * 1000.0);
    }
    println!(
        "4. search.query 0-FTS semantic+fuzzy (5k, cold/warm1/warm2/max): {:.2} / {:.2} / {:.2} / {:.2} ms",
        sem_ms[0], sem_ms[1], sem_ms[3], sem_ms.iter().cloned().fold(0.0f64, f64::max)
    );

    // 5. Incremental no-op watch_root rescan over clean real-media root (2nd call measures pure steady-state poll)
    if real_copied > 0 {
        let _ = dispatch(&engine, Request { jsonrpc: Some("2.0".into()), id: json!(1), method: "library.rescan_root".into(), params: json!({ "library_id": lib_id }) });
        let t = Instant::now();
        let _ = dispatch(
            &engine,
            Request {
                jsonrpc: Some("2.0".into()),
                id: json!(1),
                method: "library.rescan_root".into(),
                params: json!({ "library_id": lib_id }),
            },
        );
        println!(
            "5. library.rescan_root steady-state no-op ({real_copied} real files): {:.2} ms",
            t.elapsed().as_secs_f64() * 1000.0
        );
    }

    println!("6. Peak RSS: {:.1} MB", rss_mb());
    Ok(())
}
