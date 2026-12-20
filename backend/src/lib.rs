pub mod asset_mutations;
mod clock_alignment;
mod clock_preview;
mod backup_audit;
mod batch_edit;
pub mod db;
pub mod db_migrations;
pub mod engine;
pub mod eval;
pub mod export_crypto;
pub mod export_ops;
pub mod export_pq_crypto;
pub mod export_restore;
mod export_stream_crypto;
mod resumable_export;
pub mod face_model;
pub mod faces;
pub mod faces_ops;
pub mod geo_offline;
pub mod job_checkpoints;
pub mod library_merge;
pub mod library_ops;
pub mod library_remap;
mod library_tools;
pub mod media_dedup;
pub mod media_quality;
pub mod metadata;
pub mod model_lifecycle;
pub mod model_runtime;
pub mod models;
pub mod payload_hash;
#[cfg(target_os = "macos")]
pub mod onnx_analysis;
#[cfg(target_os = "macos")]
pub mod onnx_faces;
#[cfg(target_os = "macos")]
pub mod onnx_nsfw;
#[cfg(target_os = "macos")]
pub mod onnx_yolox;
pub mod people_ops;
pub mod people_review;
pub mod personal_concepts;
pub mod personal_search;
pub mod pipeline;
#[cfg(target_os = "macos")]
pub mod pixels;
pub mod privacy_guard;
pub mod provenance;
pub mod query_meta;
pub mod query_ops;
pub mod rpc;
mod scan_cache;
mod scan_events;
mod scan_index;
pub mod scanner;
pub(crate) mod scanner_probe;
pub mod scheduler;
#[cfg(target_os = "macos")]
pub mod scheduler_analysis;
#[cfg(target_os = "macos")]
mod scheduler_writers;
#[cfg(not(target_os = "macos"))]
mod scheduler_quality;
mod search_direct;
pub mod search_hybrid;
pub mod search_ranking;
pub mod semantic_tags;
#[cfg(target_os = "macos")]
pub mod siglip2;
pub mod siglip2_vectors;
#[cfg(not(target_os = "macos"))]
pub use siglip2_vectors as siglip2;
pub mod speech_asr;
pub mod tag_lexicon;
pub mod text_index;
pub mod thumbnails;
pub mod vault_crypto;
pub mod vault_ops;
pub mod vault_transfer;
#[cfg(target_os = "macos")]
pub mod video_analysis;
pub mod video_io;
#[cfg(any(test, target_os = "macos"))]
mod video_pending;
#[cfg(target_os = "macos")]
mod video_persist;
pub mod video_pipeline;
pub mod video_segment_vectors;
#[cfg(target_os = "macos")]
pub mod vision_ocr;
pub mod watch_roots;

pub use engine::Engine;

#[cfg(test)]
mod tests {
    use super::{
        models::*,
        rpc::{dispatch, Request},
        scanner, Engine,
    };
    use serde_json::json;
    use std::fs;
    use tempfile::tempdir;

    #[test]
    fn schema_and_library_create_are_real() {
        let root = tempdir().unwrap();
        fs::write(root.path().join("photo.jpg"), b"jpeg-test-data").unwrap();
        let engine = Engine::memory().unwrap();
        let created = engine
            .library_create(LibraryCreateParams {
                name: "测试库".into(),
                db_dir: root.path().join("db").to_string_lossy().into(),
                initial_root_paths: vec![root.path().to_string_lossy().into()],
            })
            .unwrap();
        assert!(created["library_id"].as_str().unwrap().starts_with("lib-"));
        let listed = engine
            .assets_list(AssetsListParams {
                library_id: created["library_id"].as_str().unwrap().into(),
                album_id: None,
                ai_provenance_kind: None,
                online_only: None,
                cursor: None,
                limit: 50,
            })
            .unwrap();
        assert_eq!(listed["total_count"], 1);
    }

    #[test]
    fn live_photo_and_xmp_are_one_logical_asset() {
        let root = tempdir().unwrap();
        fs::write(root.path().join("IMG_0001.jpg"), b"jpeg").unwrap();
        fs::write(root.path().join("IMG_0001.mov"), b"movie").unwrap();
        fs::write(root.path().join("IMG_0001.xmp"), b"<xmpmeta/>").unwrap();
        let engine = Engine::memory().unwrap();
        let created = engine
            .library_create(LibraryCreateParams {
                name: "实况库".into(),
                db_dir: root.path().join("db").to_string_lossy().into(),
                initial_root_paths: vec![root.path().to_string_lossy().into()],
            })
            .unwrap();
        let id = created["library_id"].as_str().unwrap().to_string();
        let listed = engine
            .assets_list(AssetsListParams {
                library_id: id,
                album_id: None,
                ai_provenance_kind: None,
                online_only: None,
                cursor: None,
                limit: 50,
            })
            .unwrap();
        assert_eq!(listed["total_count"], 1);
        let detail = engine
            .asset_detail(AssetsDetailParams {
                asset_id: listed["items"][0]["asset_id"].as_str().unwrap().into(),
            })
            .unwrap();
        assert_eq!(detail["files"].as_array().unwrap().len(), 3);
    }

    #[test]
    fn rpc_dispatches_system_ping_and_invalid_method() {
        let engine = Engine::memory().unwrap();
        let ok = dispatch(
            &engine,
            Request {
                jsonrpc: Some("2.0".into()),
                id: json!(1),
                method: "system.ping".into(),
                params: json!({}),
            },
        );
        assert!(ok.result.is_some());
        let bad = dispatch(
            &engine,
            Request {
                jsonrpc: Some("2.0".into()),
                id: json!(2),
                method: "missing".into(),
                params: json!({}),
            },
        );
        assert_eq!(bad.error.unwrap().code, -32601);
    }

    #[test]
    fn quick_hash_changes_when_sample_changes() {
        let root = tempdir().unwrap();
        let path = root.path().join("a.bin");
        fs::write(&path, vec![1u8; 100_000]).unwrap();
        let first = scanner::quick_hash(&path, fs::metadata(&path).unwrap().len())
            .unwrap()
            .0;
        fs::write(&path, vec![2u8; 100_000]).unwrap();
        let second = scanner::quick_hash(&path, fs::metadata(&path).unwrap().len())
            .unwrap()
            .0;
        assert_ne!(first, second);
    }

    #[test]
    fn mcp_view_excludes_vault_assets() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        let media = dir.path().join("media");
        std::fs::create_dir(&media)?;
        std::fs::write(media.join("vault-test.jpg"), b"test photo")?;
        let path = dir.path().join("index.sqlite");
        let engine = Engine::open(&path)?;
        let library = engine.library_create(LibraryCreateParams {
            name: "Test".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })?;
        let conn = rusqlite::Connection::open(&path)?;
        conn.execute("UPDATE logical_assets SET vault_state = 'encrypted_vault'", [])?;
        let asset_id: String = conn.query_row("SELECT asset_id FROM logical_assets", [], |row| row.get(0))?;
        let mcp = Engine::open_for_mcp(&path)?;
        let query = SearchQueryParams {
            library_id: library["library_id"].as_str().unwrap().into(),
            query: "vault".into(),
            filters: None,
            limit: 10,
        };
        // 加固后：私密保险箱资产在主库普通搜索与 MCP 视图中均彻底屏蔽，仅解锁后可通过 vault.list 浏览
        assert_eq!(engine.search(query.clone())?["total_matched"], 0);
        assert_eq!(
            engine
                .asset_detail(AssetsDetailParams { asset_id: asset_id.clone() })
                .unwrap_err()
                .to_string(),
            "VAULT_LOCKED"
        );
        assert_eq!(mcp.search(query)?["total_matched"], 0);
        assert_eq!(
            mcp.asset_detail(AssetsDetailParams { asset_id })
                .unwrap_err()
                .to_string(),
            "ASSET_NOT_FOUND"
        );
        Ok(())
    }

    #[test]
    fn system_ping_is_lock_free_while_db_mutex_is_held() -> anyhow::Result<()> {
        let engine = Engine::memory()?;
        let _held = engine.db.lock().unwrap();
        let ping = engine.system_ping();
        assert_eq!(ping["contract_version"], "1.0.0");
        assert_eq!(ping["db_path"], ":memory:");
        Ok(())
    }

    #[test]
    fn scanner_skips_hidden_junk_and_reads_header_dimensions() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        fs::create_dir_all(dir.path().join(".Trashes"))?;
        fs::create_dir_all(dir.path().join("$RECYCLE.BIN"))?;
        fs::create_dir_all(dir.path().join("2024"))?;
        fs::write(dir.path().join(".Trashes/deleted.jpg"), b"trash")?;
        fs::write(dir.path().join("$RECYCLE.BIN/win.jpg"), b"recycle")?;
        fs::write(dir.path().join("._IMG_0001.jpg"), b"appledouble")?;

        // Minimal PNG header (320 x 240)
        let mut png = Vec::new();
        png.extend_from_slice(b"\x89PNG\r\n\x1a\n");
        png.extend_from_slice(&13u32.to_be_bytes());
        png.extend_from_slice(b"IHDR");
        png.extend_from_slice(&320u32.to_be_bytes());
        png.extend_from_slice(&240u32.to_be_bytes());
        png.extend_from_slice(&[8, 2, 0, 0, 0]);
        fs::write(dir.path().join("2024/sample.png"), &png)?;

        // Minimal JPEG header with SOF0 (640 x 480) + SOS
        let jpeg: &[u8] = &[
            0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x04, 0x00, 0x00, 0xFF, 0xC0, 0x00, 0x0B, 0x08,
            0x01, 0xE0, // height = 480
            0x02, 0x80, // width = 640
            0x03, 0x01, 0x11, 0x00, 0xFF, 0xDA,
        ];
        fs::write(dir.path().join("2024/photo.jpg"), jpeg)?;

        let scanned = scanner::scan_root(dir.path())?;
        assert_eq!(scanned.len(), 2);
        let jpg = scanned.iter().find(|f| f.rel_path == "2024/photo.jpg").unwrap();
        let png_item = scanned.iter().find(|f| f.rel_path == "2024/sample.png").unwrap();
        assert_eq!((jpg.width, jpg.height), (Some(640), Some(480)));
        assert_eq!((png_item.width, png_item.height), (Some(320), Some(240)));

        let mut stream = scanner::StreamingRootScanner::new(dir.path().to_path_buf())?;
        let batch = stream.next_batch(50, None);
        assert!(stream.is_done());
        assert_eq!(batch.len(), 2);
        Ok(())
    }

    #[test]
    fn mount_root_is_idempotent_for_duplicate_path() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        fs::write(dir.path().join("a.jpg"), b"\xff\xd8\xff\xe0\x00\x04\x00\x00\xff\xd9")?;
        let engine = Engine::memory()?;
        let lib = engine.library_create(LibraryCreateParams {
            name: "dup-root-test".into(),
            db_dir: dir.path().to_string_lossy().to_string(),
            initial_root_paths: vec![],
        })?;
        let lib_id = lib["library_id"].as_str().unwrap().to_string();
        let abs = dir.path().to_string_lossy().to_string();
        let r1 = engine.mount_root(LibraryMountRootParams {
            library_id: lib_id.clone(),
            abs_path: abs.clone(),
            display_name: None,
            auto_ingest_new: Some(true),
        })?;
        let r2 = engine.mount_root(LibraryMountRootParams {
            library_id: lib_id.clone(),
            abs_path: format!("{abs}/"),
            display_name: None,
            auto_ingest_new: Some(true),
        })?;
        assert_eq!(r1["root_id"], r2["root_id"]);
        let roots = engine.library_list_roots(serde_json::json!({ "library_id": lib_id }))?;
        assert_eq!(roots["roots"].as_array().unwrap().len(), 1);
        Ok(())
    }

    #[test]
    fn semantic_job_truth_reconciliation_and_manual_reanalyze() -> anyhow::Result<()> {
        let dir = tempfile::tempdir()?;
        fs::write(dir.path().join("p1.jpg"), b"\xff\xd8\xff\xe0\x00\x04a1\xff\xd9")?;
        fs::write(dir.path().join("p2.jpg"), b"\xff\xd8\xff\xe0\x00\x04b2\xff\xd9")?;
        let engine = Engine::memory()?;
        let lib = engine.library_create(LibraryCreateParams {
            name: "sem-reconcile".into(),
            db_dir: dir.path().to_string_lossy().to_string(),
            initial_root_paths: vec![dir.path().to_string_lossy().to_string()],
        })?;
        let lib_id = lib["library_id"].as_str().unwrap().to_string();
        {
            let db = engine.db.lock().unwrap();
            let now = crate::db::Database::now();
            // 已安装模型时挂载会预建一行，移除它以便固定模拟的任务 ID。
            db.conn.execute(
                "DELETE FROM background_jobs WHERE library_id = ?1 AND job_type = 'semantic_embed'",
                [&lib_id],
            )?;
            // 模拟历史假完成：background_jobs 被写成 completed 2/2，但数据库里实际 0 条语义向量
            db.conn.execute(
                "INSERT OR REPLACE INTO background_jobs(job_id, library_id, job_type, title, status, schedule_policy, total_items, processed_items, failed_items, current_item_label, created_at, updated_at)
                 VALUES('job-sem-fake', ?1, 'semantic_embed', 'SigLIP2 开放语义向量', 'completed', 'immediate', 2, 2, 0, 'done', ?2, ?2)",
                rusqlite::params![lib_id, now],
            )?;
        }

        let status = engine.jobs_status(JobsParams { library_id: lib_id.clone() })?;
        let sem = status["jobs"]
            .as_array()
            .unwrap()
            .iter()
            .find(|j| j["job_type"] == "semantic_embed")
            .unwrap();
        assert_eq!(sem["total_items"], 2);
        assert_eq!(sem["processed_items"], 0);
        assert_ne!(sem["status"], "completed");

        // 暂停后手动触发全库重识别：应自动重置并解除暂停进入 queued
        engine.set_policy(SetPolicyParams { library_id: lib_id.clone(), policy: "paused".into() })?;
        let re = engine.jobs_reanalyze(serde_json::json!({
            "library_id": lib_id,
            "job_type": "semantic_embed",
            "force_all": true
        }))?;
        assert_eq!(re["status"], "queued");
        assert_eq!(re["online_total"], 2);

        let status_after = engine.jobs_status(JobsParams { library_id: lib_id })?;
        assert_ne!(status_after["global_policy"], "paused");
        let sem_after = status_after["jobs"]
            .as_array()
            .unwrap()
            .iter()
            .find(|j| j["job_type"] == "semantic_embed")
            .unwrap();
        // 入队成功不表示当前设备能执行模型。核实真实存储行，再独立检查对外状态。
        let db = engine.db.lock().unwrap();
        let stored: String = db.conn.query_row(
            "SELECT status FROM background_jobs WHERE job_id = 'job-sem-fake'", [], |r| r.get(0),
        )?;
        assert_eq!(stored, "queued");
        let sibling: String = db.conn.query_row(
            "SELECT status FROM background_jobs WHERE job_type = 'thumbnail_gen'", [], |r| r.get(0),
        )?;
        assert_eq!(sibling, "paused");
        #[cfg(target_os = "macos")]
        let available = crate::siglip2::vision_available();
        #[cfg(not(target_os = "macos"))]
        let available = false;
        if available {
            assert_eq!(sem_after["status"], "queued");
        } else {
            assert_eq!(sem_after["status"], "paused");
            assert!(sem_after["current_item_label"].as_str().unwrap().contains("SigLIP2"));
        }
        Ok(())
    }
}
