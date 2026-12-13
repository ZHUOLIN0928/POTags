use anyhow::Result;
#[cfg(target_os = "macos")]
use potags_core::{
    model_lifecycle::{force_unload_all_models, unload_idle_models},
    models::*,
    siglip2, video_analysis, Engine,
};
#[cfg(target_os = "macos")]
use rusqlite::Connection;
#[cfg(target_os = "macos")]
use std::{
    fs,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

#[cfg(target_os = "macos")]
fn current_rss_mb() -> f64 {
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

#[cfg(not(target_os = "macos"))]
fn main() -> Result<()> {
    anyhow::bail!("video_eval_bench requires the macOS media and inference frameworks")
}

#[cfg(target_os = "macos")]
fn main() -> Result<()> {
    let src_dir_str = std::env::var("POTAGS_TEST_MEDIA").unwrap_or_else(|_| "./test-media".into());
    let src_dir = Path::new(src_dir_str.as_str());
    // 精选 5 段不同来源与体积的真实视频（短片 2.3MB / 5.3MB / 22MB / DJI 航拍 68MB / iPhone 长视频 216MB）
    let picks = [
        "20260818_212445_iPhone17.mov",
        "20260818_204821_iPhone17.mov",
        "20260818_213832_Video.mov",
        "20260818_225446_DJI.mp4",
        "20260818_225730_iPhone.mp4",
    ];
    let tmp = tempfile::tempdir()?;
    let media = tmp.path().join("media");
    fs::create_dir_all(&media)?;

    let mut total_bytes = 0u64;
    let mut staged: Vec<PathBuf> = Vec::new();
    for name in picks {
        let src = src_dir.join(name);
        if src.is_file() {
            total_bytes += fs::metadata(&src)?.len();
            let dst = media.join(name);
            fs::copy(&src, &dst)?;
            staged.push(dst);
        }
    }

    let rss_start = current_rss_mb();
    let db_path = tmp.path().join("video_eval.sqlite");
    let engine = Engine::open(&db_path)?;

    let t_scan = Instant::now();
    let lib = engine.library_create(LibraryCreateParams {
        name: "VideoEval".into(),
        db_dir: tmp.path().to_string_lossy().into(),
        initial_root_paths: vec![media.to_string_lossy().into()],
    })?["library_id"]
        .as_str()
        .unwrap()
        .to_string();
    let scan_ms = t_scan.elapsed().as_millis();

    let t_pipe = Instant::now();
    let mut peak_rss = current_rss_mb();
    for _ in 0..40 {
        let n = engine.run_scheduler_once()?;
        peak_rss = peak_rss.max(current_rss_mb());
        if n == 0 {
            break;
        }
    }
    let pipe_sec = t_pipe.elapsed().as_secs_f64();

    println!("=== POTags v2 视频管线真实素材基准报告 ===");
    println!(
        "样本数: {} 段视频 ({:.1} MB) | 快速入库(含真实时长与宽高探测): {} ms | 全链路分析总耗时: {:.2} s",
        staged.len(),
        total_bytes as f64 / (1024.0 * 1024.0),
        scan_ms,
        pipe_sec
    );

    let list = engine.assets_list(AssetsListParams {
        library_id: lib.clone(),
        album_id: Some("smart-videos".into()),
        ai_provenance_kind: None,
        online_only: None,
        cursor: None,
        limit: 20,
    })?;
    let conn = Connection::open(&db_path)?;
    let qvec = if siglip2::text_available() {
        siglip2::embed_text("night street lights and city view").ok()
    } else {
        None
    };

    for item in list["items"].as_array().unwrap() {
        let aid = item["asset_id"].as_str().unwrap();
        let detail = engine.asset_detail(AssetsDetailParams { asset_id: aid.into() })?;
        let tl = detail["signals"]
            .as_array()
            .unwrap()
            .iter()
            .find(|s| s["extractor_name"] == "potags_video_timeline")
            .unwrap();
        let p = &tl["payload_json"];
        let dur_s = p["duration_ms"].as_f64().unwrap_or(0.0) / 1000.0;
        let fps = p["fps"].as_f64().unwrap_or(30.0);
        let raw_frames = (dur_s * fps).round() as u64;
        let sampled = p["sampled_frames"].as_u64().unwrap_or(0);
        let kept = p["kept_segments"].as_u64().unwrap_or(0);
        let audio_segs = p["audio_activity_segments"].as_array().map(|a| a.len()).unwrap_or(0);
        let jump = qvec
            .as_ref()
            .and_then(|v| video_analysis::best_matching_segment(&conn, aid, v).ok().flatten())
            .map(|(s, e, sc)| format!("[{:.1}s-{:.1}s] score={:.3}", s as f64 / 1000.0, e as f64 / 1000.0, sc))
            .unwrap_or_else(|| "-".into());
        println!(
            "  {} | {:.1}s ({}x{} @ {:.0}fps, 原始~{}帧 -> 抽样{} -> 压缩代表帧{}段, 压缩率 {:.1}x) | 音频活跃段={} | 语义跳转={}",
            item["primary_filename"].as_str().unwrap_or(""),
            dur_s,
            p["width"].as_u64().unwrap_or(0),
            p["height"].as_u64().unwrap_or(0),
            fps,
            raw_frames,
            sampled,
            kept,
            raw_frames as f64 / kept.max(1) as f64,
            audio_segs,
            jump
        );
    }

    let tq = Instant::now();
    let search_res = engine.search(SearchQueryParams {
        library_id: lib,
        query: "城市夜景灯光".into(),
        filters: Some(SearchFilters {
            media_kind: Some("video".into()),
            ..Default::default()
        }),
        limit: 3,
    })?;
    peak_rss = peak_rss.max(current_rss_mb());
    let top_video = search_res["items"]
        .as_array()
        .and_then(|a| a.first())
        .and_then(|i| i["primary_filename"].as_str())
        .unwrap_or("-");
    println!(
        "视频开放语义搜索(\"城市夜景灯光\", media_kind=video): top1={} ({} ms, matched={})",
        top_video,
        tq.elapsed().as_millis(),
        search_res["total_matched"]
    );

    let unloaded = unload_idle_models(Duration::ZERO) + force_unload_all_models();
    println!(
        "内存占用(RSS): 启动 {:.1} MB -> 峰值 {:.1} MB -> 卸载 {} 模型后 {:.1} MB",
        rss_start,
        peak_rss,
        unloaded,
        current_rss_mb()
    );
    Ok(())
}
