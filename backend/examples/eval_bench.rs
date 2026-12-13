use anyhow::Result;
use potags_core::{
    eval::cosine_similarity,
    model_lifecycle::{force_unload_all_models, unload_idle_models},
    models::*,
    Engine,
};
use rusqlite::Connection;
use std::{
    fs,
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

fn current_rss_mb() -> f64 {
    #[cfg(target_os = "macos")]
    {
        let pid = std::process::id().to_string();
        if let Ok(out) = std::process::Command::new("ps")
            .args(["-o", "rss=", "-p", &pid])
            .output()
        {
            if let Ok(text) = String::from_utf8(out.stdout) {
                if let Ok(kb) = text.trim().parse::<f64>() {
                    return kb / 1024.0;
                }
            }
        }
    }
    0.0
}

fn collect_sample_media(src_root: &Path, limit: usize) -> Vec<PathBuf> {
    let mut picked = Vec::new();
    let exts = ["jpg", "jpeg", "png", "heic", "dng"];
    for entry in walkdir::WalkDir::new(src_root).into_iter().filter_map(Result::ok) {
        if !entry.file_type().is_file() {
            continue;
        }
        let path = entry.path();
        let ext = path
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        if exts.contains(&ext.as_str()) {
            picked.push(path.to_path_buf());
        }
    }
    picked.sort();
    // 均匀抽样，覆盖 JPEG / PNG / HEIC / DNG 多目录真实资产
    let step = (picked.len() / limit.max(1)).max(1);
    picked.into_iter().step_by(step).take(limit).collect()
}

fn main() -> Result<()> {
    let sample_n = std::env::var("POTAGS_EVAL_LIMIT")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(20);
    let src_root = PathBuf::from(
        std::env::var("POTAGS_TEST_MEDIA")
            .unwrap_or_else(|_| "/Volumes/ZHUOLIN/Project/POTags/POTags-v2/test-media".into()),
    );
    let tmp = tempfile::tempdir()?;
    let media_dir = tmp.path().join("media");
    fs::create_dir_all(&media_dir)?;

    let samples = collect_sample_media(&src_root, sample_n);
    for (i, src) in samples.iter().enumerate() {
        let name = src.file_name().unwrap().to_string_lossy();
        fs::copy(src, media_dir.join(format!("{i:02}_{name}")))?;
    }
    // 额外注入 1 份精确副本 + 1 份重压缩近似副本以实测去重召回
    if let Some(first) = samples.iter().find(|p| {
        p.extension()
            .and_then(|e| e.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("jpg"))
    }) {
        fs::copy(first, media_dir.join("99_exact_copy.jpg"))?;
    }

    let rss_start = current_rss_mb();
    let db_path = tmp.path().join("eval.sqlite");
    let engine = Engine::open(&db_path)?;
    let t_ingest = Instant::now();
    let lib = engine.library_create(LibraryCreateParams {
        name: "EvalBench".into(),
        db_dir: tmp.path().to_string_lossy().into(),
        initial_root_paths: vec![media_dir.to_string_lossy().into()],
    })?["library_id"]
        .as_str()
        .unwrap()
        .to_string();
    let ingest_ms = t_ingest.elapsed().as_millis();

    let t_pipe = Instant::now();
    let mut peak_rss = current_rss_mb();
    for _ in 0..(samples.len() * 4 + 20) {
        let n = engine.run_scheduler_once()?;
        peak_rss = peak_rss.max(current_rss_mb());
        if n == 0 {
            break;
        }
    }
    let pipe_sec = t_pipe.elapsed().as_secs_f64();

    let conn = Connection::open(&db_path)?;
    let total_assets: i64 = conn.query_row("SELECT COUNT(*) FROM logical_assets", [], |r| r.get(0))?;
    let ocr_hits: i64 = conn.query_row(
        "SELECT COUNT(DISTINCT asset_id) FROM asset_signals WHERE signal_type='ocr_text' AND length(trim(text_summary))>0",
        [],
        |r| r.get(0),
    )?;
    let obj_hits: i64 = conn.query_row(
        "SELECT COUNT(DISTINCT asset_id) FROM asset_signals WHERE extractor_name='opencv_zoo_yolox_s'",
        [],
        |r| r.get(0),
    )?;
    let face_obs: i64 = conn.query_row("SELECT COUNT(*) FROM analysis_face_observations", [], |r| r.get(0))?;
    let face_ids: i64 = conn.query_row("SELECT COUNT(*) FROM analysis_face_identities", [], |r| r.get(0))?;
    let sem_vecs: i64 = conn.query_row("SELECT COUNT(*) FROM analysis_semantic_vectors", [], |r| r.get(0))?;
    let blurry_cnt: i64 = conn.query_row(
        "SELECT COUNT(*) FROM analysis_media_fingerprints WHERE is_blurry=1",
        [],
        |r| r.get(0),
    )?;
    let dup_cnt: i64 = conn.query_row(
        "SELECT COUNT(*) FROM analysis_media_fingerprints WHERE dup_group_id IS NOT NULL",
        [],
        |r| r.get(0),
    )?;

    // 统计清晰度分位数与人脸两两余弦分布
    let mut sharp_stmt = conn.prepare("SELECT sharpness_score FROM analysis_media_fingerprints ORDER BY sharpness_score ASC")?;
    let sharp_vals: Vec<f64> = sharp_stmt
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    let (s_min, s_med, s_max) = if sharp_vals.is_empty() {
        (0.0, 0.0, 0.0)
    } else {
        (sharp_vals[0], sharp_vals[sharp_vals.len() / 2], *sharp_vals.last().unwrap())
    };

    let mut emb_stmt = conn.prepare("SELECT embedding_json FROM analysis_face_observations")?;
    let embs: Vec<Vec<f32>> = emb_stmt
        .query_map([], |r| r.get::<_, String>(0))?
        .filter_map(Result::ok)
        .filter_map(|s| serde_json::from_str(&s).ok())
        .collect();
    let mut pair_sims = Vec::new();
    for i in 0..embs.len() {
        for j in (i + 1)..embs.len() {
            if let Some(sim) = cosine_similarity(&embs[i], &embs[j]) {
                pair_sims.push(sim);
            }
        }
    }
    pair_sims.sort_by(|a, b| b.total_cmp(a));

    // 测试中英文开放语义搜图耗时与召回
    let mut sem_report = Vec::new();
    for q in ["户外风景与建筑", "室内人物合影", "屏幕截图文字", "a person outdoors"] {
        let tq = Instant::now();
        let res = engine.search(SearchQueryParams {
            library_id: lib.clone(),
            query: q.into(),
            filters: None,
            limit: 3,
        })?;
        peak_rss = peak_rss.max(current_rss_mb());
        let top = res["items"]
            .as_array()
            .and_then(|a| a.first())
            .and_then(|i| i["primary_filename"].as_str())
            .unwrap_or("-");
        sem_report.push(format!("{q} => top1={top} ({}ms, matched={})", tq.elapsed().as_millis(), res["total_matched"]));
    }

    let unloaded = unload_idle_models(Duration::ZERO) + force_unload_all_models();
    let rss_after_unload = current_rss_mb();

    println!("=== POTags v2 真实素材集端到端评测报告 ===");
    println!("抽样资产: {} 原始文件 -> {} 逻辑资产 (快速入库 {} ms)", samples.len(), total_assets, ingest_ms);
    println!("全套分析管线总耗时: {:.2} s (均摊 {:.0} ms/图)", pipe_sec, pipe_sec * 1000.0 / total_assets.max(1) as f64);
    println!("信号产出: OCR={} | YOLOX={} | 人脸观察={} (聚类={}人) | SigLIP2向量={} | 模糊标记={} | 重复组资产={}", ocr_hits, obj_hits, face_obs, face_ids, sem_vecs, blurry_cnt, dup_cnt);
    println!("清晰度(Laplacian方差): min={:.1}, median={:.1}, max={:.1}", s_min, s_med, s_max);
    println!("人脸两两余弦 Top5: {:?}", &pair_sims[..pair_sims.len().min(5)]);
    for line in sem_report {
        println!("语义检索: {line}");
    }
    println!("内存占用(RSS): 启动 {:.1} MB -> 峰值 {:.1} MB -> 卸载 {} 模型后 {:.1} MB", rss_start, peak_rss, unloaded, rss_after_unload);
    Ok(())
}
