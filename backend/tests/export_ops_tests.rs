use image::{ImageBuffer, Rgb};
use potags_core::{
    models::{ExportCreateParams, LibraryCreateParams, RestoreParams},
    thumbnails::generate_offline_thumbnail,
    Engine,
};
use rusqlite::{params, Connection};
use serde_json::Value;
use std::{
    fs::{self, File},
    io::Read,
    path::{Path, PathBuf},
};
use tar::Archive;
use tempfile::{tempdir, TempDir};

struct Fixture {
    _dir: TempDir,
    db_path: PathBuf,
    media_dir: PathBuf,
    engine: Engine,
    library_id: String,
    asset_id: String,
}

fn setup_fixture() -> Fixture {
    let dir = tempdir().unwrap();
    let media_dir = dir.path().join("media");
    let sub_dir = media_dir.join("2026");
    fs::create_dir_all(&sub_dir).unwrap();

    let img_path = sub_dir.join("sample.png");
    let img: ImageBuffer<Rgb<u8>, Vec<u8>> = ImageBuffer::from_fn(120, 80, |x, y| {
        Rgb([(x % 255) as u8, (y % 255) as u8, 128])
    });
    img.save(&img_path).unwrap();

    let db_dir = dir.path().join("db");
    let db_path = db_dir.join("index.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let created = engine
        .library_create(LibraryCreateParams {
            name: "测试影集".into(),
            db_dir: db_dir.to_string_lossy().into(),
            initial_root_paths: vec![media_dir.to_string_lossy().into()],
        })
        .unwrap();
    let library_id = created["library_id"].as_str().unwrap().to_string();

    let conn = Connection::open(&db_path).unwrap();
    let asset_id: String = conn
        .query_row("SELECT asset_id FROM logical_assets LIMIT 1", [], |r| r.get(0))
        .unwrap();
    conn.execute(
        "UPDATE logical_assets
         SET rating = 5, is_favorite = 1, location_label = '上海 · 徐汇',
             camera_make = 'Apple', camera_model = 'iPhone 16 Pro',
             captured_at = '2026-05-01T10:20:30Z', ai_provenance_kind = 'ai_generated'
         WHERE asset_id = ?1",
        [&asset_id],
    )
    .unwrap();
    let now = "2026-05-01T10:21:00Z";
    conn.execute(
        "INSERT OR REPLACE INTO asset_signals(
            signal_id, asset_id, signal_type, extractor_name, extractor_version,
            confidence, text_summary, payload_json, created_at, updated_at
         ) VALUES(?1, ?2, 'ocr_text', 'apple_vision_ocr', '1.0', 0.96, ?3, ?4, ?5, ?5)",
        params![
            "sig-ocr-1",
            asset_id,
            "Invoice <A&B> \"Total\" > 100",
            r#"{"lines":["Invoice <A&B> \"Total\" > 100"]}"#,
            now
        ],
    )
    .unwrap();
    conn.execute(
        "INSERT OR REPLACE INTO asset_signals(
            signal_id, asset_id, signal_type, extractor_name, extractor_version,
            confidence, text_summary, payload_json, created_at, updated_at
         ) VALUES(?1, ?2, 'ai_provenance', 'potags_prov', '1.0', 0.92, ?3, ?4, ?5, ?5)",
        params![
            "sig-ai-1",
            asset_id,
            "Midjourney v7 <test&check>",
            r#"{"generator":"Midjourney"}"#,
            now
        ],
    )
    .unwrap();
    conn.execute(
        "INSERT OR REPLACE INTO asset_signals(
            signal_id, asset_id, signal_type, extractor_name, extractor_version,
            confidence, text_summary, payload_json, created_at, updated_at
         ) VALUES(?1, ?2, 'c2pa_manifest', 'potags_c2pa', '1.0', 1.0, ?3, ?4, ?5, ?5)",
        params![
            "sig-c2pa-1",
            asset_id,
            "C2PA Signed <Studio & Lab>",
            r#"{"issuer":"Studio"}"#,
            now
        ],
    )
    .unwrap();
    conn.execute(
        "INSERT INTO asset_id_aliases(old_asset_id, canonical_asset_id, reason, created_at)
         VALUES('temp:legacy-alias-1', ?1, 'blake3_promotion', ?2)",
        params![asset_id, now],
    )
    .unwrap();

    Fixture {
        _dir: dir,
        db_path,
        media_dir,
        engine,
        library_id,
        asset_id,
    }
}

#[test]
fn export_files_only_copies_content_resolves_alias_and_records_manifest() {
    let fx = setup_fixture();
    let out_dir = tempdir().unwrap();

    let res = fx
        .engine
        .export_create(ExportCreateParams {
            library_id: fx.library_id.clone(),
            asset_ids: vec!["temp:legacy-alias-1".into()],
            mode: "files_only".into(),
            target_path: out_dir.path().to_string_lossy().into(),
            passphrase_ref: None,
        })
        .unwrap();

    let export_id = res["export_id"].as_str().unwrap();
    assert!(export_id.starts_with("exp-"));
    assert!(res["job_id"].as_str().unwrap().starts_with("job-"));

    let exported = out_dir.path().join("2026/sample.png");
    assert!(exported.is_file());
    assert_eq!(
        fs::read(&exported).unwrap(),
        fs::read(fx.media_dir.join("2026/sample.png")).unwrap()
    );

    let conn = Connection::open(&fx.db_path).unwrap();
    let (mode, count, b3): (String, i64, String) = conn
        .query_row(
            "SELECT mode, asset_count, manifest_blake3 FROM export_manifests WHERE export_id = ?1",
            [export_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap();
    assert_eq!(mode, "files_only");
    assert_eq!(count, 1);
    assert_eq!(b3.len(), 64);

    let bad_mode = fx
        .engine
        .export_create(ExportCreateParams {
            library_id: fx.library_id.clone(),
            asset_ids: vec![fx.asset_id.clone()],
            mode: "unsupported_mode".into(),
            target_path: out_dir.path().to_string_lossy().into(),
            passphrase_ref: None,
        })
        .unwrap_err();
    assert_eq!(bad_mode.to_string(), "INVALID_PARAMS");

    let missing_lib = fx
        .engine
        .export_create(ExportCreateParams {
            library_id: "lib-does-not-exist".into(),
            asset_ids: vec![fx.asset_id.clone()],
            mode: "files_only".into(),
            target_path: out_dir.path().to_string_lossy().into(),
            passphrase_ref: None,
        })
        .unwrap_err();
    assert_eq!(missing_lib.to_string(), "LIBRARY_NOT_FOUND");
}

#[test]
fn export_embed_metadata_writes_escaped_xmp_sidecar() {
    let fx = setup_fixture();
    let out_dir = tempdir().unwrap();

    fx.engine
        .export_create(ExportCreateParams {
            library_id: fx.library_id.clone(),
            asset_ids: vec![fx.asset_id.clone()],
            mode: "embed_metadata".into(),
            target_path: out_dir.path().to_string_lossy().into(),
            passphrase_ref: None,
        })
        .unwrap();

    assert!(out_dir.path().join("2026/sample.png").is_file());
    let xmp_path = out_dir.path().join("2026/sample.xmp");
    assert!(xmp_path.is_file());

    let xmp = fs::read_to_string(&xmp_path).unwrap();
    assert!(xmp.starts_with("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"));
    assert!(xmp.contains("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\">"));
    assert!(xmp.contains("<xmp:Rating>5</xmp:Rating>"));
    assert!(xmp.contains(&format!("<potags:AssetID>{}</potags:AssetID>", fx.asset_id)));
    assert!(xmp.contains("<photoshop:City>上海 · 徐汇</photoshop:City>"));
    assert!(xmp.contains("<tiff:Make>Apple</tiff:Make>"));
    assert!(xmp.contains("<tiff:Model>iPhone 16 Pro</tiff:Model>"));
    assert!(xmp.contains("<exif:DateTimeOriginal>2026-05-01T10:20:30Z</exif:DateTimeOriginal>"));
    assert!(xmp.contains("<potags:AIProvenance>ai_generated (Midjourney v7 &lt;test&amp;check&gt;)</potags:AIProvenance>"));
    assert!(xmp.contains("<potags:OCRText>Invoice &lt;A&amp;B&gt; &quot;Total&quot; &gt; 100</potags:OCRText>"));
    assert!(xmp.contains("<potags:C2PASummary>C2PA Signed &lt;Studio &amp; Lab&gt;</potags:C2PASummary>"));
    assert!(xmp.contains("<dc:subject>"));
    assert!(xmp.contains("<rdf:li>favorite</rdf:li>"));
    assert!(!xmp.contains("<A&B>"));
}

#[test]
fn export_bundle_with_index_packs_manifest_and_media() {
    let fx = setup_fixture();
    let out_dir = tempdir().unwrap();

    fx.engine
        .export_create(ExportCreateParams {
            library_id: fx.library_id.clone(),
            asset_ids: vec![fx.asset_id.clone()],
            mode: "bundle_with_index".into(),
            target_path: out_dir.path().to_string_lossy().into(),
            passphrase_ref: None,
        })
        .unwrap();

    let tar_path = out_dir.path().join("potags-bundle.tar");
    assert!(tar_path.is_file());

    let mut archive = Archive::new(File::open(&tar_path).unwrap());
    let mut manifest_json = None;
    let mut media_bytes = None;
    for entry in archive.entries().unwrap() {
        let mut entry = entry.unwrap();
        let path = entry.path().unwrap().to_string_lossy().into_owned();
        let mut buf = Vec::new();
        entry.read_to_end(&mut buf).unwrap();
        if path == "potags-manifest.json" {
            manifest_json = Some(serde_json::from_slice::<Value>(&buf).unwrap());
        } else if path == "files/2026/sample.png" {
            media_bytes = Some(buf);
        }
    }

    let manifest = manifest_json.expect("potags-manifest.json missing from bundle");
    assert_eq!(manifest["library_name"], "测试影集");
    assert_eq!(manifest["assets"].as_array().unwrap().len(), 1);
    assert_eq!(manifest["assets"][0]["asset_id"], fx.asset_id);
    assert_eq!(
        media_bytes.expect("media file missing from bundle"),
        fs::read(fx.media_dir.join("2026/sample.png")).unwrap()
    );
}

#[test]
fn export_encrypted_archive_and_restore_roundtrip() {
    let fx = setup_fixture();
    let out_dir = tempdir().unwrap();
    let secret = "super-secret-passphrase-2026!";

    let empty_err = fx
        .engine
        .export_create(ExportCreateParams {
            library_id: fx.library_id.clone(),
            asset_ids: vec![fx.asset_id.clone()],
            mode: "encrypted_archive".into(),
            target_path: out_dir.path().to_string_lossy().into(),
            passphrase_ref: Some(String::new()),
        })
        .unwrap_err();
    assert_eq!(empty_err.to_string(), "CRYPTO_AUTH_FAILED");

    let exported = fx
        .engine
        .export_create(ExportCreateParams {
            library_id: fx.library_id.clone(),
            asset_ids: vec![fx.asset_id.clone()],
            mode: "encrypted_archive".into(),
            target_path: out_dir.path().to_string_lossy().into(),
            passphrase_ref: Some(secret.into()),
        })
        .unwrap();
    let export_id = exported["export_id"].as_str().unwrap();
    let archive_path = out_dir.path().join("archive.potagsenc");
    assert!(archive_path.is_file());
    assert!(fs::read(&archive_path).unwrap().starts_with(b"POTAGSENC4\n"));
    assert!(exported["recovery_key"]
        .as_str()
        .is_some_and(|k| k.starts_with("POTAGS-REC-")));
    assert_eq!(
        exported["archive_path"].as_str(),
        Some(archive_path.to_string_lossy().as_ref())
    );

    // Verify export_manifests stores cipher + salt metadata and NEVER the plaintext passphrase.
    let src_conn = Connection::open(&fx.db_path).unwrap();
    let (cipher, kdf_json): (Option<String>, Option<String>) = src_conn
        .query_row(
            "SELECT cipher_suite, kdf_params_json FROM export_manifests WHERE export_id = ?1",
            [export_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(cipher.as_deref(), Some("xchacha20-poly1305-pq4"));
    let kdf_text = kdf_json.unwrap();
    assert!(kdf_text.contains("argon2id"));
    assert!(kdf_text.contains("salt"));
    assert!(!kdf_text.contains(secret));

    // Restore into a fresh database engine.
    let restore_root = tempdir().unwrap();
    let restore_db = restore_root.path().join("restored.sqlite");
    let restore_engine = Engine::open(&restore_db).unwrap();

    let wrong_err = restore_engine
        .restore(RestoreParams {
            archive_path: archive_path.to_string_lossy().into(),
            restore_dir: restore_root.path().join("wrong").to_string_lossy().into(),
            passphrase_ref: "wrong-passphrase".into(),
        })
        .unwrap_err();
    assert_eq!(wrong_err.to_string(), "CRYPTO_AUTH_FAILED");

    let restore_dir = restore_root.path().join("unpacked");
    let restored = restore_engine
        .restore(RestoreParams {
            archive_path: archive_path.to_string_lossy().into(),
            restore_dir: restore_dir.to_string_lossy().into(),
            passphrase_ref: secret.into(),
        })
        .unwrap();
    let restored_lib_id = restored["restored_library_id"].as_str().unwrap();
    assert!(restored_lib_id.starts_with("lib-"));
    assert!(restored["job_id"].as_str().unwrap().starts_with("job-"));

    let restored_file = restore_dir.join("files/2026/sample.png");
    assert!(restored_file.is_file());
    assert_eq!(
        fs::read(&restored_file).unwrap(),
        fs::read(fx.media_dir.join("2026/sample.png")).unwrap()
    );

    let dst_conn = Connection::open(&restore_db).unwrap();
    let (asset_count, rating, ai_kind): (i64, i64, String) = dst_conn
        .query_row(
            "SELECT count(*), max(rating), max(ai_provenance_kind)
             FROM logical_assets WHERE origin_library_id = ?1",
            [restored_lib_id],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .unwrap();
    assert_eq!(asset_count, 1);
    assert_eq!(rating, 5);
    assert_eq!(ai_kind, "ai_generated");

    let sig_count: i64 = dst_conn
        .query_row("SELECT count(*) FROM asset_signals", [], |r| r.get(0))
        .unwrap();
    assert!(sig_count >= 3);

    let fts_hits: i64 = dst_conn
        .query_row(
            "SELECT count(*) FROM fts_asset_search WHERE fts_asset_search MATCH 'Invoice'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(fts_hits, 1);
}

#[test]
fn generate_offline_thumbnail_creates_resized_jpeg_and_handles_edge_cases() {
    let dir = tempdir().unwrap();
    let db_path = dir.path().join("index.sqlite");
    let src_png = dir.path().join("large.png");

    let large: ImageBuffer<Rgb<u8>, Vec<u8>> = ImageBuffer::from_fn(1200, 800, |x, y| {
        Rgb([(x % 255) as u8, (y % 255) as u8, 64])
    });
    large.save(&src_png).unwrap();

    let thumb = generate_offline_thumbnail(&db_path, "b3:test-asset-123", &src_png)
        .unwrap()
        .expect("thumbnail should be generated for valid PNG");
    let (rel_path, w, h) = thumb;
    assert!(rel_path.starts_with("thumbs/"));
    assert!(rel_path.ends_with(".jpg"));
    assert!(w <= 512 && h <= 512);
    assert_eq!(w, 512);
    assert!(h >= 340 && h <= 342);

    let thumb_abs = dir.path().join(&rel_path);
    assert!(thumb_abs.is_file());
    let decoded = image::open(&thumb_abs).unwrap();
    assert_eq!(decoded.width(), w);
    assert_eq!(decoded.height(), h);

    // :memory: DB and non-image bytes must gracefully return Ok(None).
    assert!(
        generate_offline_thumbnail(Path::new(":memory:"), "b3:mem", &src_png)
            .unwrap()
            .is_none()
    );
    let stub = dir.path().join("not_an_image.jpg");
    fs::write(&stub, b"not-real-jpeg-bytes").unwrap();
    assert!(
        generate_offline_thumbnail(&db_path, "b3:stub", &stub)
            .unwrap()
            .is_none()
    );
}

#[test]
fn export_rejects_short_passphrase_non_archive_and_oversized_legacy_without_oom() {
    let fx = setup_fixture();
    let out_dir = tempdir().unwrap();

    for bad_pass in ["   ", "ab", "123"] {
        let err = fx
            .engine
            .export_create(ExportCreateParams {
                library_id: fx.library_id.clone(),
                asset_ids: vec![fx.asset_id.clone()],
                mode: "encrypted_archive".into(),
                target_path: out_dir.path().to_string_lossy().into(),
                passphrase_ref: Some(bad_pass.into()),
            })
            .unwrap_err();
        assert_eq!(err.to_string(), "CRYPTO_AUTH_FAILED");
    }

    // 非法魔数文件直接拒绝
    let garbage = out_dir.path().join("garbage.bin");
    fs::write(&garbage, b"NOT_AN_ARCHIVE_AT_ALL").unwrap();
    let err = fx
        .engine
        .restore(RestoreParams {
            archive_path: garbage.to_string_lossy().into(),
            restore_dir: out_dir.path().join("out_g").to_string_lossy().into(),
            passphrase_ref: "valid-pass".into(),
        })
        .unwrap_err();
    assert_eq!(err.to_string(), "CRYPTO_AUTH_FAILED");

    // 稀疏 > 512 MiB 的旧格式文件必须在整文件读入前被拒绝（避免 OOM）
    let huge = out_dir.path().join("huge_v1.potagsenc");
    {
        use std::io::Write;
        let mut f = File::create(&huge).unwrap();
        f.write_all(b"POTAGSENC1salt\0").unwrap();
        f.set_len(513 * 1024 * 1024).unwrap();
    }
    let err = fx
        .engine
        .restore(RestoreParams {
            archive_path: huge.to_string_lossy().into(),
            restore_dir: out_dir.path().join("out_h").to_string_lossy().into(),
            passphrase_ref: "valid-pass".into(),
        })
        .unwrap_err();
    assert_eq!(err.to_string(), "CRYPTO_AUTH_FAILED");
}

#[test]
fn restore_collision_mints_remap_id_instead_of_mutating_b3_prefix() {
    let fx = setup_fixture();
    let out_dir = tempdir().unwrap();
    let secret = "collision-pass-2026";
    let exported = fx
        .engine
        .export_create(ExportCreateParams {
            library_id: fx.library_id.clone(),
            asset_ids: vec![fx.asset_id.clone()],
            mode: "encrypted_archive".into(),
            target_path: out_dir.path().to_string_lossy().into(),
            passphrase_ref: Some(secret.into()),
        })
        .unwrap();
    let archive_path = exported["archive_path"].as_str().unwrap().to_string();

    // 恢复到同一个数据库以触发 asset_id 冲突
    let restored = fx
        .engine
        .restore(RestoreParams {
            archive_path,
            restore_dir: out_dir.path().join("collided").to_string_lossy().into(),
            passphrase_ref: secret.into(),
        })
        .unwrap();
    let restored_lib_id = restored["restored_library_id"].as_str().unwrap();

    let conn = Connection::open(&fx.db_path).unwrap();
    let new_id: String = conn
        .query_row(
            "SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1",
            [restored_lib_id],
            |r| r.get(0),
        )
        .unwrap();
    assert!(new_id.starts_with("remap-"), "expected remap- prefix, got {new_id}");
    assert!(!new_id.contains('#'));
}
