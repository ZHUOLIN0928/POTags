use super::complete_job_if_empty;
use crate::{
    db::Database,
    model_lifecycle::{configured_model_ttl, plan_for_policy, sample_system_metrics, unload_idle_models},
    Engine,
};
use anyhow::Result;
use serde_json::json;
use std::collections::HashSet;
use std::sync::{
    atomic::{AtomicU64, Ordering},
    Mutex, OnceLock,
};
use std::time::{Duration, Instant};

static SCHED_TICK_SEQ: AtomicU64 = AtomicU64::new(0);
static FAST_TICK_SEQ: AtomicU64 = AtomicU64::new(0);
static HEAVY_TICK_SEQ: AtomicU64 = AtomicU64::new(0);
static LAST_SCAN_RESUME: OnceLock<Mutex<Option<Instant>>> = OnceLock::new();
const SCAN_RESUME_INTERVAL: Duration = Duration::from_secs(30);

pub(crate) fn reset_scan_resume_throttle() {
    let lock = LAST_SCAN_RESUME.get_or_init(|| Mutex::new(None));
    *lock.lock().unwrap_or_else(|e| e.into_inner()) = None;
}

fn maybe_resume_interrupted_scans(engine: &Engine) {
    // 首轮立即检查，之后每 30s 最多续跑一次中断的扫盘断点，避免每秒执行 4 表 JSON JOIN
    let should_resume = {
        let lock = LAST_SCAN_RESUME.get_or_init(|| Mutex::new(None));
        let mut last = lock.lock().unwrap_or_else(|e| e.into_inner());
        if last.is_none_or(|t| t.elapsed() >= SCAN_RESUME_INTERVAL) {
            *last = Some(Instant::now());
            true
        } else {
            false
        }
    };
    if should_resume {
        let _ = crate::job_checkpoints::resume_interrupted_scans(engine);
    }
}

impl Engine {
    fn active_libraries_with_policies(&self) -> Result<Vec<(String, String)>> {
        self.with_read_conn(|conn| {
            let mut stmt = conn.prepare(
                "SELECT l.library_id,
                        COALESCE(
                            (SELECT p.policy FROM analysis_library_policy p WHERE p.library_id = l.library_id),
                            CASE WHEN EXISTS(
                                SELECT 1 FROM background_jobs j
                                WHERE j.library_id = l.library_id
                                  AND j.status IN ('queued', 'running')
                                  AND j.schedule_policy = 'immediate'
                            ) THEN 'immediate' ELSE 'idle_only' END
                        ) AS effective_policy
                 FROM libraries l
                 WHERE l.merge_state = 'active'
                 ORDER BY CASE effective_policy WHEN 'immediate' THEN 0 WHEN 'auto' THEN 1 ELSE 2 END,
                          l.library_id",
            )?;
            let rows = stmt.query_map([], |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)))?;
            Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
        })
    }

    fn paused_types_for_library(&self, library_id: &str) -> Result<HashSet<String>> {
        self.with_read_conn(|conn| {
            let mut stmt = conn.prepare(
                "SELECT DISTINCT job_type FROM background_jobs WHERE library_id = ?1 AND status = 'paused'",
            )?;
            let mut rows = stmt
                .query_map([library_id], |r| r.get::<_, String>(0))?
                .collect::<rusqlite::Result<HashSet<_>>>()?;
            if crate::video_pending::is_video_timeline_paused(conn, library_id) {
                rows.insert("video_timeline".into());
            }
            Ok(rows)
        })
    }

    fn has_active_jobs(&self, library_id: &str) -> bool {
        // 空闲态先通过 WAL 读池确认是否存在待收敛的 queued/running 任务，彻底避免空转时抢占全局写锁
        self.with_read_conn(|conn| {
            Ok(conn
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM background_jobs WHERE library_id = ?1 AND status IN ('queued', 'running'))",
                    [library_id],
                    |r| r.get::<_, i64>(0),
                )
                .unwrap_or(0)
                != 0)
        })
        .unwrap_or(true)
    }

    fn complete_fast_jobs_if_empty(&self, library_id: &str) -> Result<()> {
        let db = self.db_lock();
        let now = Database::now();
        complete_job_if_empty(
            &db.conn,
            library_id,
            "blake3_hash",
            "SELECT 1 FROM file_instances f JOIN watch_roots r ON r.root_id = f.watch_root_id WHERE r.library_id = ?2 AND f.hash_state = 'pending'",
            &now,
        )?;
        if db.path.as_os_str() != ":memory:" {
            complete_job_if_empty(
                &db.conn,
                library_id,
                "thumbnail_gen",
                "SELECT 1 FROM logical_assets a JOIN file_instances f ON f.asset_id = a.asset_id JOIN watch_roots r ON r.root_id = f.watch_root_id WHERE r.library_id = ?2 AND r.is_online = 1 AND f.role = 'primary' AND a.vault_state = 'none' AND a.is_deleted = 0 AND a.thumb_rel_path IS NULL",
                &now,
            )?;
        }
        Ok(())
    }

    /// 快车道调度：仅执行断点续扫、BLAKE3 哈希与缩略图生成，确保不被视频/AI重分析阻塞。
    pub fn run_fast_lane_tick_adaptive(&self) -> Result<(usize, u64)> {
        let libs = self.active_libraries_with_policies()?;
        maybe_resume_interrupted_scans(self);

        let metrics = sample_system_metrics();
        let tick_seq = FAST_TICK_SEQ.fetch_add(1, Ordering::Relaxed);
        let mut processed = 0usize;
        let mut min_sleep_ms: Option<u64> = None;

        for (id, policy) in libs {
            if policy == "paused" {
                continue;
            }
            let paused_types = self.paused_types_for_library(&id)?;
            let plan = plan_for_policy(&policy, metrics, tick_seq, false);
            min_sleep_ms = Some(min_sleep_ms.map_or(plan.sleep_ms, |ms| ms.min(plan.sleep_ms)));
            let mut lib_processed = 0usize;
            if plan.hash_batch > 0 && !paused_types.contains("blake3_hash") {
                lib_processed += self.run_hash_batch(&id, plan.hash_batch)?;
            }
            if plan.thumb_batch > 0 && !paused_types.contains("thumbnail_gen") {
                lib_processed += self.run_thumbnail_batch(&id, plan.thumb_batch)?;
            }
            processed += lib_processed;
            if (lib_processed > 0 || tick_seq % 8 == 0) && self.has_active_jobs(&id) {
                self.complete_fast_jobs_if_empty(&id)?;
            }
        }
        if processed > 0 {
            self.emit_event("events.jobs_changed", json!({ "lane": "fast", "processed": processed }));
        }
        Ok((processed, min_sleep_ms.unwrap_or(1000)))
    }

    /// 重车道调度：执行图像 AI 分析、视频时间轴解析、分析任务收敛与闲置模型卸载。
    pub fn run_heavy_lane_tick_adaptive(&self) -> Result<(usize, u64)> {
        let res = self.run_heavy_lane_inner();
        if let Some(ttl) = configured_model_ttl() {
            unload_idle_models(ttl);
        }
        res
    }

    fn run_heavy_lane_inner(&self) -> Result<(usize, u64)> {
        let libs = self.active_libraries_with_policies()?;
        let metrics = sample_system_metrics();
        let tick_seq = HEAVY_TICK_SEQ.fetch_add(1, Ordering::Relaxed);
        let mut processed = 0usize;
        let mut min_sleep_ms: Option<u64> = None;
        let mut relieved = false;

        for (id, policy) in libs {
            if policy == "paused" {
                continue;
            }
            let paused_types = self.paused_types_for_library(&id)?;
            let plan = plan_for_policy(&policy, metrics, tick_seq, false);
            min_sleep_ms = Some(min_sleep_ms.map_or(plan.sleep_ms, |ms| ms.min(plan.sleep_ms)));
            if plan.relieve_memory && !relieved {
                unload_idle_models(Duration::from_secs(10));
                relieved = true;
            }
            let mut lib_processed = 0usize;
            if plan.image_batch > 0 {
                #[cfg(target_os = "macos")]
                {
                    lib_processed += self.run_image_analysis_batch_filtered(&id, plan.image_batch, &paused_types)?;
                }
                #[cfg(not(target_os = "macos"))]
                {
                    lib_processed += self.run_image_analysis_batch(&id, plan.image_batch)?;
                }
            }
            #[cfg(target_os = "macos")]
            if plan.video_batch > 0
                && !paused_types.contains("video_timeline")
                && !(paused_types.contains("ocr_extract") && paused_types.contains("semantic_embed"))
            {
                lib_processed += self.run_video_analysis_batch(&id, plan.video_batch)?;
            }
            processed += lib_processed;
            if (lib_processed > 0 || tick_seq % 8 == 0) && self.has_active_jobs(&id) {
                #[cfg(target_os = "macos")]
                {
                    let db = self.db_lock();
                    let now = Database::now();
                    crate::scheduler_analysis::complete_analysis_jobs_if_empty(&db.conn, &id, &now)?;
                }
            }
        }
        if processed > 0 {
            self.emit_event("events.jobs_changed", json!({ "lane": "heavy", "processed": processed }));
        }
        Ok((processed, min_sleep_ms.unwrap_or(1000)))
    }

    /// 供测试与前台显式触发：无视空闲窗口，直接执行一轮完整调度。
    pub fn run_scheduler_once(&self) -> Result<usize> {
        Ok(self.run_scheduler_inner(true)?.0)
    }

    /// 供 `potagsd` 后台常驻循环调用：严格遵守 4 档策略（`paused` / `idle_only` / `auto` / `immediate`）与自适应节流。
    pub fn run_scheduler_background_tick(&self) -> Result<usize> {
        Ok(self.run_scheduler_background_tick_adaptive()?.0)
    }

    pub fn run_scheduler_background_tick_adaptive(&self) -> Result<(usize, u64)> {
        let result = self.run_scheduler_inner(false);
        if let Some(ttl) = configured_model_ttl() {
            unload_idle_models(ttl);
        }
        result
    }

    fn run_scheduler_inner(&self, ignore_idle_gate: bool) -> Result<(usize, u64)> {
        let libs = self.active_libraries_with_policies()?;
        maybe_resume_interrupted_scans(self);

        let metrics = sample_system_metrics();
        let tick_seq = SCHED_TICK_SEQ.fetch_add(1, Ordering::Relaxed);
        let mut processed = 0usize;
        let mut min_sleep_ms: Option<u64> = None;
        let mut relieved = false;

        for (id, policy) in libs {
            if policy == "paused" {
                continue;
            }
            let paused_types = self.paused_types_for_library(&id)?;
            let plan = plan_for_policy(&policy, metrics, tick_seq, ignore_idle_gate);
            min_sleep_ms = Some(min_sleep_ms.map_or(plan.sleep_ms, |ms| ms.min(plan.sleep_ms)));
            if plan.relieve_memory && !relieved {
                unload_idle_models(Duration::from_secs(10));
                relieved = true;
            }
            let mut lib_processed = 0usize;
            if plan.hash_batch > 0 && !paused_types.contains("blake3_hash") {
                lib_processed += self.run_hash_batch(&id, plan.hash_batch)?;
            }
            if plan.thumb_batch > 0 && !paused_types.contains("thumbnail_gen") {
                lib_processed += self.run_thumbnail_batch(&id, plan.thumb_batch)?;
            }
            if plan.image_batch > 0 {
                #[cfg(target_os = "macos")]
                {
                    lib_processed += self.run_image_analysis_batch_filtered(&id, plan.image_batch, &paused_types)?;
                }
                #[cfg(not(target_os = "macos"))]
                {
                    lib_processed += self.run_image_analysis_batch(&id, plan.image_batch)?;
                }
            }
            #[cfg(target_os = "macos")]
            if plan.video_batch > 0
                && !paused_types.contains("video_timeline")
                && !(paused_types.contains("ocr_extract") && paused_types.contains("semantic_embed"))
            {
                lib_processed += self.run_video_analysis_batch(&id, plan.video_batch)?;
            }
            processed += lib_processed;

            if (ignore_idle_gate || lib_processed > 0 || tick_seq % 8 == 0) && self.has_active_jobs(&id) {
                self.complete_fast_jobs_if_empty(&id)?;
                #[cfg(target_os = "macos")]
                {
                    let db = self.db_lock();
                    let now = Database::now();
                    crate::scheduler_analysis::complete_analysis_jobs_if_empty(&db.conn, &id, &now)?;
                }
            }
        }
        if processed > 0 {
            self.emit_event("events.jobs_changed", json!({ "lane": "combined", "processed": processed }));
        }
        Ok((processed, min_sleep_ms.unwrap_or(1000)))
    }
}
