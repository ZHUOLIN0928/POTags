use potags_core::{
    models::{AssetsDetailParams, AssetsListParams, LibraryCreateParams, SearchFilters, SearchQueryParams},
    speech_asr::{best_matching_transcript_segment, probe_speech_capability},
    Engine,
};
use rusqlite::Connection;
use serde_json::json;
use tempfile::tempdir;

#[test]
fn video_asr_transcript_upsert_search_and_timestamp_jump() {
    let dir = tempdir().unwrap();
    let media = dir.path().join("media");
    std::fs::create_dir_all(&media).unwrap();
    std::fs::write(media.join("vlog_ride.mp4"), b"dummy-video-bytes").unwrap();

    let db_path = dir.path().join("asr.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib = engine
        .library_create(LibraryCreateParams {
            name: "视频字幕测试库".into(),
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
    let video_id = listed["items"][0]["asset_id"].as_str().unwrap().to_string();

    // 1. 模拟 Swift App（持有 Info.plist 语音权限）通过标准 RPC 回写 Apple Speech 离线字幕分段
    let res = engine
        .upsert_signal(json!({
            "asset_id": video_id,
            "signal_type": "exif_extended",
            "extractor_name": "potags_video_asr",
            "extractor_version": "1",
            "payload_json": {
                "locale": "zh-CN",
                "engine": "apple_speech_on_device",
                "segments": [
                    { "start_ms": 1200, "end_ms": 4800, "text": "大家好，今天沿着江边骑公路车", "confidence": 0.94 },
                    { "start_ms": 6200, "end_ms": 9500, "text": "前面就是晚霞和跨江大桥", "confidence": 0.91 }
                ]
            }
        }))
        .unwrap();
    assert_eq!(res["video_asr"]["status"], "completed");
    assert_eq!(res["video_asr"]["segment_count"], 2);

    // 2. 用视频里的台词关键词搜视频，FTS5 应直接命中
    let found = engine
        .search(SearchQueryParams {
            library_id: lib_id.clone(),
            query: "跨江大桥".into(),
            filters: Some(SearchFilters {
                media_kind: Some("video".into()),
                ..Default::default()
            }),
            limit: 10,
        })
        .unwrap();
    assert_eq!(found["items"].as_array().unwrap().len(), 1);
    assert_eq!(found["items"][0]["asset_id"], video_id);

    // 3. 精准定位命中台词的秒级跳转时间段
    let conn = Connection::open(&db_path).unwrap();
    let hit = best_matching_transcript_segment(&conn, &video_id, "跨江大桥")
        .unwrap()
        .expect("should match second transcript segment");
    assert_eq!((hit.start_ms, hit.end_ms), (6200, 9500));

    // 4. assets.detail 应返回完整 potags_video_asr 结构化字幕分段
    let detail = engine.asset_detail(AssetsDetailParams { asset_id: video_id }).unwrap();
    let asr_sig = detail["signals"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["extractor_name"] == "potags_video_asr")
        .expect("potags_video_asr signal missing");
    assert_eq!(asr_sig["payload_json"]["segment_count"], 2);
    assert_eq!(asr_sig["payload_json"]["segments"][0]["start_ms"], 1200);

    // 5. 原生 macOS Speech 离线能力探测安全返回（不触发 TCC 崩溃）
    let cap = probe_speech_capability();
    #[cfg(target_os = "macos")]
    assert!(
        cap.on_device_locales.contains(&"zh-CN") || !cap.auth_status.is_empty(),
        "macOS speech capability probe should report clean status: {cap:?}"
    );
}

#[test]
fn unsuccessful_refresh_preserves_last_usable_subtitles_and_search() {
    use potags_core::speech_asr::{apply_video_asr_signal, persist_video_transcript, VideoTranscript};
    let mut db = potags_core::db::Database::open(":memory:").unwrap();
    let tx = db.conn.transaction().unwrap();
    tx.execute_batch(
        "INSERT INTO libraries(library_id,name,created_at,updated_at) VALUES('lib','demo','t','t');
         INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,imported_at,updated_at)
         VALUES('clip','lib','video','clip.mov','t','t');",
    ).unwrap();
    let failed = |status: &str| {
        persist_video_transcript(
            &tx, "lib", "clip",
            &VideoTranscript {
                status: status.into(), locale: "en-US".into(), engine: "fixture".into(),
                full_text: String::new(), segments: vec![],
            },
            "retry",
        ).unwrap();
    };
    let saved = || -> String {
        tx.query_row(
            "SELECT payload_json FROM asset_signals WHERE asset_id='clip' AND extractor_name='potags_video_asr'",
            [], |r| r.get(0),
        ).unwrap()
    };
    failed("permission_required");
    assert_eq!(serde_json::from_str::<serde_json::Value>(&saved()).unwrap()["status"], "permission_required");
    apply_video_asr_signal(&tx, "clip", &json!({
        "segments":[{"start_ms":1200,"end_ms":2700,"text":"blueberry","confidence":0.93}]
    }), "first").unwrap();
    let original = saved();
    for status in ["audio_decode_error", "denied", "timeout", "no_audio_activity"] {
        failed(status);
        assert_eq!(saved(), original);
        let hit = best_matching_transcript_segment(&tx, "clip", "blueberry").unwrap().unwrap();
        assert_eq!((hit.start_ms, hit.end_ms), (1200, 2700));
        assert!(tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM fts_asset_search WHERE asset_id='clip' AND fts_asset_search MATCH 'blueberry')",
            [], |r| r.get::<_, bool>(0),
        ).unwrap());
    }
    apply_video_asr_signal(&tx, "clip", &json!({"full_text":"raspberry"}), "next").unwrap();
    failed("asr_error");
    assert!(saved().contains("raspberry"));
    assert!(best_matching_transcript_segment(&tx, "clip", "blueberry").unwrap().is_none());
}
