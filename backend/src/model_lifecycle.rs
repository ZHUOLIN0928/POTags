use anyhow::Result;
use std::{
    sync::{Mutex, OnceLock, RwLock},
    time::{Duration, Instant},
};

const DEFAULT_TTL_SECS: u64 = 120;
const DEFAULT_IDLE_THRESHOLD_SECS: f64 = 30.0;
const DEFAULT_MAX_MEMORY_MB: u64 = 4096;
const DEFAULT_WORKER_CONCURRENCY: usize = 4;
const DEFAULT_IDLE_MAX_CPU_PCT: f64 = 55.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RuntimePerformanceConfig {
    pub max_memory_mb: u64,
    pub worker_concurrency: usize,
    pub idle_threshold_secs: f64,
    pub idle_require_ac_power: bool,
    pub idle_max_cpu_pct: f64,
    pub model_ttl_secs: u64,
}

impl RuntimePerformanceConfig {
    fn from_env() -> Self {
        let max_memory_mb = std::env::var("POTAGS_MAX_MEMORY_MB")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(DEFAULT_MAX_MEMORY_MB);
        let worker_concurrency = std::env::var("POTAGS_WORKER_CONCURRENCY")
            .ok()
            .and_then(|v| v.parse::<usize>().ok())
            .unwrap_or(DEFAULT_WORKER_CONCURRENCY)
            .clamp(1, 8);
        let idle_threshold_secs = std::env::var("POTAGS_IDLE_THRESHOLD_SECS")
            .ok()
            .and_then(|v| v.parse::<f64>().ok())
            .unwrap_or(DEFAULT_IDLE_THRESHOLD_SECS)
            .clamp(3.0, 3600.0);
        let idle_require_ac_power = std::env::var("POTAGS_IDLE_REQUIRE_AC")
            .ok()
            .as_deref()
            == Some("1");
        let idle_max_cpu_pct = std::env::var("POTAGS_IDLE_MAX_CPU_PCT")
            .ok()
            .and_then(|v| v.parse::<f64>().ok())
            .unwrap_or(DEFAULT_IDLE_MAX_CPU_PCT)
            .clamp(15.0, 95.0);
        let model_ttl_secs = std::env::var("POTAGS_MODEL_TTL_SECS")
            .ok()
            .and_then(|v| v.parse::<u64>().ok())
            .unwrap_or(DEFAULT_TTL_SECS);
        Self {
            max_memory_mb,
            worker_concurrency,
            idle_threshold_secs,
            idle_require_ac_power,
            idle_max_cpu_pct,
            model_ttl_secs,
        }
    }
}

static RUNTIME_PERF: OnceLock<RwLock<RuntimePerformanceConfig>> = OnceLock::new();

pub fn runtime_performance_config() -> RuntimePerformanceConfig {
    *RUNTIME_PERF
        .get_or_init(|| RwLock::new(RuntimePerformanceConfig::from_env()))
        .read()
        .unwrap()
}

pub fn update_runtime_performance_config(cfg: RuntimePerformanceConfig) {
    let lock = RUNTIME_PERF.get_or_init(|| RwLock::new(RuntimePerformanceConfig::from_env()));
    let mut guard = lock.write().unwrap();
    *guard = RuntimePerformanceConfig {
        max_memory_mb: cfg.max_memory_mb,
        worker_concurrency: cfg.worker_concurrency.clamp(1, 8),
        idle_threshold_secs: cfg.idle_threshold_secs.clamp(3.0, 3600.0),
        idle_require_ac_power: cfg.idle_require_ac_power,
        idle_max_cpu_pct: cfg.idle_max_cpu_pct.clamp(15.0, 95.0),
        model_ttl_secs: cfg.model_ttl_secs,
    };
}

/// 带闲置 TTL 自动释放语义的模型句柄槽，守住 16GB 统一内存红线。
pub struct ModelSlot<T> {
    inner: Mutex<Option<CachedModel<T>>>,
}

struct CachedModel<T> {
    value: T,
    last_used: Instant,
}

impl<T> ModelSlot<T> {
    pub const fn new() -> Self {
        Self {
            inner: Mutex::new(None),
        }
    }

    pub fn with_model<R>(
        &self,
        loader: impl FnOnce() -> Result<T>,
        f: impl FnOnce(&mut T) -> Result<R>,
    ) -> Result<R> {
        let mut guard = self.inner.lock().unwrap();
        if guard.is_none() {
            let value = loader()?;
            *guard = Some(CachedModel {
                value,
                last_used: Instant::now(),
            });
        }
        let cached = guard.as_mut().expect("model loaded");
        cached.last_used = Instant::now();
        f(&mut cached.value)
    }

    pub fn unload_if_idle(&self, ttl: Duration) -> bool {
        let mut guard = self.inner.lock().unwrap();
        let expired = guard
            .as_ref()
            .is_some_and(|entry| entry.last_used.elapsed() >= ttl);
        if expired {
            *guard = None;
            return true;
        }
        false
    }

    pub fn force_unload(&self) -> bool {
        let mut guard = self.inner.lock().unwrap();
        guard.take().is_some()
    }

    pub fn is_loaded(&self) -> bool {
        self.inner.lock().unwrap().is_some()
    }
}

pub fn configured_model_ttl() -> Option<Duration> {
    let secs = runtime_performance_config().model_ttl_secs;
    if secs == 0 {
        None
    } else {
        Some(Duration::from_secs(secs.max(5)))
    }
}

pub fn configured_idle_threshold_secs() -> f64 {
    runtime_performance_config().idle_threshold_secs
}

/// 复用 macOS 原生 CoreGraphics API 查询用户最后一次键鼠交互以来的空闲秒数。
#[cfg(target_os = "macos")]
pub fn system_idle_seconds() -> f64 {
    // kCGEventSourceStateCombinedSessionState = 0, kCGAnyInputEventType = u32::MAX
    extern "C" {
        fn CGEventSourceSecondsSinceLastEventType(state_id: i32, event_type: u32) -> f64;
    }
    let secs = unsafe { CGEventSourceSecondsSinceLastEventType(0, u32::MAX) };
    if secs.is_finite() && secs >= 0.0 {
        secs
    } else {
        0.0
    }
}

#[cfg(not(target_os = "macos"))]
pub fn system_idle_seconds() -> f64 {
    999.0
}

/// 判断当前系统是否处于适合执行 `idle_only` 重推理的空闲窗口。
pub fn is_system_idle() -> bool {
    if std::env::var("POTAGS_FORCE_IDLE").ok().as_deref() == Some("1") {
        return true;
    }
    system_idle_seconds() >= configured_idle_threshold_secs()
}

#[derive(Debug, Clone, Copy)]
#[repr(C)]
pub struct SystemMetrics {
    pub cpu_usage_pct: f64,
    pub available_mem_pct: f64,
    pub process_rss_mb: u64,
    pub thermal_state: i32,
    pub on_ac_power: i32,
}

impl Default for SystemMetrics {
    fn default() -> Self {
        Self {
            cpu_usage_pct: 25.0,
            available_mem_pct: 50.0,
            process_rss_mb: 0,
            thermal_state: 0,
            on_ac_power: 1,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AutoTier {
    HighHeadroom,
    Balanced,
    Throttled,
}

impl AutoTier {
    pub fn label(self) -> &'static str {
        match self {
            Self::HighHeadroom => "系统充裕 · 自动提速",
            Self::Balanced => "智能均衡 · 留出富余",
            Self::Throttled => "系统繁忙 · 主动避让",
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct AdaptiveBatchPlan {
    pub tier: AutoTier,
    pub hash_batch: usize,
    pub thumb_batch: usize,
    pub image_batch: usize,
    pub video_batch: usize,
    pub sleep_ms: u64,
    pub relieve_memory: bool,
}

#[cfg(target_os = "macos")]
pub fn sample_system_metrics() -> SystemMetrics {
    extern "C" {
        fn potags_sample_system_metrics(out: *mut SystemMetrics);
    }
    let mut metrics = SystemMetrics::default();
    unsafe { potags_sample_system_metrics(&mut metrics) };
    metrics
}

#[cfg(not(target_os = "macos"))]
pub fn sample_system_metrics() -> SystemMetrics {
    SystemMetrics::default()
}

/// 根据当前 macOS CPU/可用内存/热状态/供电情况，为 `auto` 智能调度动态计算留有富余的资源预算。
pub fn classify_auto_tier(m: SystemMetrics) -> AutoTier {
    if m.thermal_state >= 2 || m.available_mem_pct < 15.0 || m.cpu_usage_pct > 62.0 {
        AutoTier::Throttled
    } else if m.thermal_state == 0 && m.available_mem_pct >= 26.0 && m.cpu_usage_pct < 32.0 && m.on_ac_power != 0 {
        AutoTier::HighHeadroom
    } else {
        AutoTier::Balanced
    }
}

pub fn plan_for_policy(policy: &str, m: SystemMetrics, tick_seq: u64, ignore_idle_gate: bool) -> AdaptiveBatchPlan {
    let cfg = runtime_performance_config();
    let conc = cfg.worker_concurrency.clamp(1, 8);
    let over_mem_limit = cfg.max_memory_mb > 0 && m.process_rss_mb >= cfg.max_memory_mb;
    let high_mem_budget = cfg.max_memory_mb == 0 || cfg.max_memory_mb >= 3072;

    match policy {
        "immediate" => {
            let img_batch = if over_mem_limit {
                1
            } else if high_mem_budget {
                (conc * 3).clamp(6, 24)
            } else {
                (conc * 2).clamp(4, 12)
            };
            AdaptiveBatchPlan {
                tier: AutoTier::HighHeadroom,
                hash_batch: (conc * 16).clamp(24, 96),
                thumb_batch: (conc * 12).clamp(20, 64),
                image_batch: img_batch,
                video_batch: if high_mem_budget { conc.clamp(2, 4) } else { 1 },
                sleep_ms: if over_mem_limit { 250 } else { 10 },
                relieve_memory: over_mem_limit,
            }
        }
        "idle_only" => {
            let power_ok = !cfg.idle_require_ac_power || m.on_ac_power != 0;
            let cpu_ok = m.cpu_usage_pct <= cfg.idle_max_cpu_pct;
            let allow_heavy = ignore_idle_gate || (is_system_idle() && power_ok && cpu_ok && !over_mem_limit);
            AdaptiveBatchPlan {
                tier: if allow_heavy { AutoTier::Balanced } else { AutoTier::Throttled },
                hash_batch: if power_ok { (conc * 4).clamp(8, 24) } else { 4 },
                thumb_batch: if power_ok { (conc * 4).clamp(8, 24) } else { 4 },
                image_batch: if allow_heavy { conc.min(4) } else { 0 },
                video_batch: if allow_heavy { 1 } else { 0 },
                sleep_ms: if allow_heavy { 250 } else { 1500 },
                relieve_memory: over_mem_limit,
            }
        }
        "auto" => {
            if ignore_idle_gate {
                return AdaptiveBatchPlan {
                    tier: AutoTier::HighHeadroom,
                    hash_batch: (conc * 6).clamp(12, 32),
                    thumb_batch: (conc * 6).clamp(12, 32),
                    image_batch: conc.clamp(2, 6),
                    video_batch: 1,
                    sleep_ms: 120,
                    relieve_memory: false,
                };
            }
            let effective_tier = if over_mem_limit {
                AutoTier::Throttled
            } else {
                classify_auto_tier(m)
            };
            match effective_tier {
                AutoTier::HighHeadroom => AdaptiveBatchPlan {
                    tier: AutoTier::HighHeadroom,
                    hash_batch: (conc * 8).clamp(16, 48),
                    thumb_batch: (conc * 8).clamp(16, 40),
                    image_batch: if high_mem_budget { conc.clamp(2, 6) } else { 2 },
                    video_batch: 1,
                    sleep_ms: 150,
                    relieve_memory: false,
                },
                AutoTier::Balanced => AdaptiveBatchPlan {
                    tier: AutoTier::Balanced,
                    hash_batch: (conc * 3).clamp(8, 20),
                    thumb_batch: (conc * 3).clamp(8, 20),
                    image_batch: 1,
                    video_batch: usize::from(tick_seq % 2 == 0),
                    sleep_ms: 800,
                    relieve_memory: false,
                },
                AutoTier::Throttled => AdaptiveBatchPlan {
                    tier: AutoTier::Throttled,
                    hash_batch: 4,
                    thumb_batch: 4,
                    image_batch: 0,
                    video_batch: 0,
                    sleep_ms: 2000,
                    relieve_memory: over_mem_limit || m.available_mem_pct < 12.0 || m.thermal_state >= 3,
                },
            }
        }
        _ => AdaptiveBatchPlan {
            tier: AutoTier::Throttled,
            hash_batch: 0,
            thumb_batch: 0,
            image_batch: 0,
            video_batch: 0,
            sleep_ms: 1500,
            relieve_memory: false,
        },
    }
}

/// 统一巡检并释放所有闲置超时的推理会话，返回本次释放的模型数量。
pub fn unload_idle_models(ttl: Duration) -> usize {
    let mut unloaded = 0;
    #[cfg(target_os = "macos")]
    {
        if crate::onnx_yolox::unload_if_idle(ttl) {
            unloaded += 1;
        }
        if crate::onnx_faces::unload_if_idle(ttl) {
            unloaded += 1;
        }
        if crate::onnx_nsfw::unload_if_idle(ttl) {
            unloaded += 1;
        }
        unloaded += crate::siglip2::unload_if_idle(ttl);
    }
    unloaded
}

/// 强制释放全部已加载的推理会话（如响应暂停/内存压力）。
pub fn force_unload_all_models() -> usize {
    let mut unloaded = 0;
    #[cfg(target_os = "macos")]
    {
        if crate::onnx_yolox::force_unload() {
            unloaded += 1;
        }
        if crate::onnx_faces::force_unload() {
            unloaded += 1;
        }
        if crate::onnx_nsfw::force_unload() {
            unloaded += 1;
        }
        unloaded += crate::siglip2::force_unload();
    }
    unloaded
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_slot_loads_reuses_and_unloads_after_ttl() {
        let slot: ModelSlot<u32> = ModelSlot::new();
        assert!(!slot.is_loaded());
        let out = slot.with_model(|| Ok(42), |v| Ok(*v + 1)).unwrap();
        assert_eq!(out, 43);
        assert!(slot.is_loaded());
        assert!(!slot.unload_if_idle(Duration::from_secs(60)));
        assert!(slot.unload_if_idle(Duration::ZERO));
        assert!(!slot.is_loaded());
    }

    #[test]
    fn auto_policy_adapts_batch_plan_to_system_headroom() {
        let idle_m = SystemMetrics { cpu_usage_pct: 12.0, available_mem_pct: 48.0, process_rss_mb: 320, thermal_state: 0, on_ac_power: 1 };
        let mid_m = SystemMetrics { cpu_usage_pct: 45.0, available_mem_pct: 22.0, process_rss_mb: 512, thermal_state: 0, on_ac_power: 1 };
        let busy_m = SystemMetrics { cpu_usage_pct: 78.0, available_mem_pct: 10.0, process_rss_mb: 900, thermal_state: 2, on_ac_power: 0 };

        let p_high = plan_for_policy("auto", idle_m, 0, false);
        let p_mid = plan_for_policy("auto", mid_m, 1, false);
        let p_low = plan_for_policy("auto", busy_m, 0, false);

        assert_eq!(p_high.tier, AutoTier::HighHeadroom);
        assert!(p_high.thumb_batch >= 20 && p_high.image_batch >= 2);
        assert_eq!(p_mid.tier, AutoTier::Balanced);
        assert!(p_mid.thumb_batch < p_high.thumb_batch && p_mid.image_batch == 1);
        assert_eq!(p_low.tier, AutoTier::Throttled);
        assert_eq!(p_low.image_batch, 0);
        assert!(p_low.relieve_memory);
    }
}
