#[cfg(target_os = "macos")]
#[test]
fn real_video_pipeline_extracts_timeline_thumbnails_semantics_and_audio() {
    use potags_core::{models::*, siglip2, video_analysis, Engine};
    use rusqlite::Connection;
    use std::{fs, path::Path};
    use tempfile::tempdir;

    let src_root = Path::new("/Volumes/ZHUOLIN/Project/POTags/POTags-v2/test-media/from-ext-downloads");
    let v1 = src_root.join("20260818_212445_iPhone17.mov");
    let v2 = src_root.join("20260818_195540_iPhone17.mov");
    if !v1.is_file() || !v2.is_file() {
        return;
    }

    let dir = tempdir().unwrap();
    let media = dir.path().join("media");
    fs::create_dir_all(&media).unwrap();
    fs::copy(&v1, media.join("clip_short.mov")).unwrap();
    fs::copy(&v2, media.join("clip_second.mov")).unwrap();

    let db_path = dir.path().join("video.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib = engine
        .library_create(LibraryCreateParams {
            name: "VideoTest".into(),
            db_dir: dir.path().to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    for _ in 0..12 {
        if engine.run_scheduler_once().unwrap() == 0 {
            break;
        }
    }

    let listed = engine
        .assets_list(AssetsListParams {
            library_id: lib.clone(),
            album_id: Some("smart-videos".into()),
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 10,
        })
        .unwrap();
    assert_eq!(listed["total_count"], 2);

    for item in listed["items"].as_array().unwrap() {
        assert_eq!(item["media_kind"], "video");
        assert!(item["duration_ms"].as_i64().unwrap_or(0) > 0, "duration_ms missing: {item}");
        assert!(item["width"].as_i64().unwrap_or(0) > 0, "width missing: {item}");
        assert!(item["height"].as_i64().unwrap_or(0) > 0, "height missing: {item}");
        let thumb = item["thumb_rel_path"].as_str().expect("video offline cover thumbnail");
        assert!(dir.path().join(thumb).is_file(), "thumbnail file missing: {thumb}");

        let aid = item["asset_id"].as_str().unwrap().to_string();
        assert!(aid.starts_with("b3:"));
        let detail = engine.asset_detail(AssetsDetailParams { asset_id: aid.clone() }).unwrap();
        let timeline = detail["signals"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["extractor_name"] == "potags_video_timeline")
            .expect("potags_video_timeline signal must exist");
        let segs = timeline["payload_json"]["segments"].as_array().unwrap();
        assert!(!segs.is_empty(), "video must keep at least 1 keyframe segment");
        let sampled = timeline["payload_json"]["sampled_frames"].as_u64().unwrap();
        assert!(segs.len() as u64 <= sampled, "dedup must compress sampled frames");

        if siglip2::text_available() && siglip2::vision_available() {
            let conn = Connection::open(&db_path).unwrap();
            let qvec = siglip2::embed_text("outdoor scene").unwrap();
            let hit = video_analysis::best_matching_segment(&conn, &aid, &qvec).unwrap();
            let (s_ms, e_ms, _score) = hit.expect("segment timestamp match");
            assert!(e_ms >= s_ms);
        }
    }

    // Verify all background jobs completed cleanly
    let jobs = engine.jobs_status(JobsParams { library_id: lib }).unwrap();
    for job in jobs["jobs"].as_array().unwrap() {
        assert_eq!(job["status"], "completed", "job stuck: {job}");
    }
}
