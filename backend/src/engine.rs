use crate::db::Database;
use anyhow::{anyhow, Result};
use rusqlite::{params, OptionalExtension};
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicBool, AtomicUsize, Ordering},
        Arc, Mutex,
    },
};
use tokio::sync::{broadcast, Notify};

const READ_POOL_SIZE: usize = 4;

#[derive(Clone)]
pub struct Engine {
    pub(crate) db: Arc<Mutex<Database>>,
    pub(crate) read_pool: Arc<Vec<Mutex<rusqlite::Connection>>>,
    pub(crate) read_rr: Arc<AtomicUsize>,
    pub(crate) db_path: Arc<PathBuf>,
    pub(crate) active_scans: Arc<Mutex<HashSet<String>>>,
    pub(crate) started: std::time::Instant,
    pub(crate) scheduler_notify: Arc<Notify>,
    pub(crate) event_tx: broadcast::Sender<String>,
    pub(crate) shutdown: Arc<AtomicBool>,
}

pub(crate) struct RootScanGuard {
    active_scans: Arc<Mutex<HashSet<String>>>,
    root_id: String,
}

impl Drop for RootScanGuard {
    fn drop(&mut self) {
        if let Ok(mut guard) = self.active_scans.lock() {
            guard.remove(&self.root_id);
        }
    }
}

impl Engine {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let db = Database::open(path)?;
        // 启动清理上次崩溃或强杀残留的保险箱临时解密预览目录，防止明文预览滞留磁盘
        let active_preview = crate::vault_ops::vault_preview_root(&db.path);
        if active_preview.is_dir() {
            let _ = std::fs::remove_dir_all(&active_preview);
        }
        if let Some(base) = db.path.parent().filter(|p| !p.as_os_str().is_empty()) {
            let legacy_preview = base.join(".potags-vault").join(".unlocked_preview");
            if legacy_preview.is_dir() {
                let _ = std::fs::remove_dir_all(&legacy_preview);
            }
        }
        let now = Database::now();
        // 启动清理无挂载目录或无活跃资产的僵尸后台任务与残留断点（保留有挂载目录时的 quick_scan 断点以支持首批前断点续扫）
        let _ = db.conn.execute(
            "UPDATE background_jobs
             SET status = 'completed',
                 total_items = 0,
                 processed_items = 0,
                 failed_items = 0,
                 current_item_label = '暂无在线媒体目录',
                 updated_at = ?1
             WHERE status != 'completed'
               AND (
                   NOT EXISTS (SELECT 1 FROM watch_roots r WHERE r.library_id = background_jobs.library_id)
                   OR (
                       job_type != 'quick_scan'
                       AND NOT EXISTS (
                           SELECT 1 FROM logical_assets a
                           WHERE a.origin_library_id = background_jobs.library_id
                             AND a.is_deleted = 0 AND a.vault_state = 'none'
                       )
                   )
               )",
            [&now],
        );
        let _ = db.conn.execute(
            "DELETE FROM job_checkpoints
             WHERE NOT EXISTS (SELECT 1 FROM watch_roots r WHERE r.library_id = job_checkpoints.library_id)
                OR (
                    job_type != 'quick_scan' AND job_type NOT LIKE 'quick_scan:%'
                    AND NOT EXISTS (
                        SELECT 1 FROM logical_assets a
                        WHERE a.origin_library_id = job_checkpoints.library_id
                          AND a.is_deleted = 0 AND a.vault_state = 'none'
                    )
                )",
            [],
        );
        // 启动真断点恢复：将上次退出/崩溃中断的 running 计算任务复位为 queued（严禁假标 completed 丢文件），
        // 保留真实 processed_items 与 job_checkpoints 断点游标，由调度器自动续跑。
        let _ = db.conn.execute(
            "UPDATE background_jobs
             SET status = 'queued',
                 current_item_label = '已从断点恢复待续',
                 updated_at = ?1
             WHERE status = 'running'",
            [&now],
        );
        // 若 quick_scan 已没有残留断点且上次中断前全部已落库，允许在 watch_roots 在线时自然收敛
        let mut readers = Vec::with_capacity(READ_POOL_SIZE);
        for _ in 0..READ_POOL_SIZE {
            if let Ok(conn) = Database::open_readonly(&db.path) {
                readers.push(Mutex::new(conn));
            } else {
                break;
            }
        }
        let db_path = Arc::new(db.path.clone());
        let (event_tx, _) = broadcast::channel(128);
        Ok(Self {
            db: Arc::new(Mutex::new(db)),
            read_pool: Arc::new(readers),
            read_rr: Arc::new(AtomicUsize::new(0)),
            db_path,
            active_scans: Arc::new(Mutex::new(HashSet::new())),
            started: std::time::Instant::now(),
            scheduler_notify: Arc::new(Notify::new()),
            event_tx,
            shutdown: Arc::new(AtomicBool::new(false)),
        })
    }

    pub fn open_for_mcp(path: impl AsRef<Path>) -> Result<Self> {
        let path = path.as_ref().to_path_buf();
        let conn = rusqlite::Connection::open_with_flags(
            &path,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
        )?;
        let db_path = Arc::new(path.clone());
        let (event_tx, _) = broadcast::channel(128);
        let engine = Self {
            db: Arc::new(Mutex::new(Database { conn, path })),
            read_pool: Arc::new(Vec::new()),
            read_rr: Arc::new(AtomicUsize::new(0)),
            db_path,
            active_scans: Arc::new(Mutex::new(HashSet::new())),
            started: std::time::Instant::now(),
            scheduler_notify: Arc::new(Notify::new()),
            event_tx,
            shutdown: Arc::new(AtomicBool::new(false)),
        };
        engine.db.lock().unwrap_or_else(|e| e.into_inner()).conn.execute_batch(
            "
            PRAGMA busy_timeout = 5000;
            PRAGMA temp_store = MEMORY;
            PRAGMA cache_size = -32000;
            PRAGMA mmap_size = 268435456;
            CREATE TEMP VIEW logical_assets AS
                SELECT * FROM main.logical_assets
                WHERE vault_state = 'none' AND is_deleted = 0;
            CREATE TEMP VIEW albums AS
                SELECT a.* FROM main.albums a
                WHERE NOT EXISTS (
                    SELECT 1 FROM main.logical_assets v
                    WHERE v.asset_id = a.cover_asset_id AND v.vault_state != 'none'
                ) AND (
                    NOT EXISTS (SELECT 1 FROM main.album_assets WHERE album_id = a.album_id)
                    OR EXISTS (
                        SELECT 1 FROM main.album_assets m
                        JOIN logical_assets p USING(asset_id)
                        WHERE m.album_id = a.album_id
                    )
                );
            PRAGMA query_only = ON;
            ",
        )?;
        Ok(engine)
    }

    pub fn memory() -> Result<Self> {
        let db = Database::memory()?;
        let db_path = Arc::new(db.path.clone());
        let (event_tx, _) = broadcast::channel(128);
        Ok(Self {
            db: Arc::new(Mutex::new(db)),
            read_pool: Arc::new(Vec::new()),
            read_rr: Arc::new(AtomicUsize::new(0)),
            db_path,
            active_scans: Arc::new(Mutex::new(HashSet::new())),
            started: std::time::Instant::now(),
            scheduler_notify: Arc::new(Notify::new()),
            event_tx,
            shutdown: Arc::new(AtomicBool::new(false)),
        })
    }

    /// 优先使用独立的 SQLite WAL 只读连接池（try_lock 优先扇出），彻底消除后台写事务与慢检索对前台 UI 的锁阻塞。
    pub(crate) fn with_read_conn<T>(&self, f: impl FnOnce(&rusqlite::Connection) -> Result<T>) -> Result<T> {
        let pool_len = self.read_pool.len();
        if pool_len > 0 {
            let start = self.read_rr.fetch_add(1, Ordering::Relaxed) % pool_len;
            for offset in 0..pool_len {
                let slot = &self.read_pool[(start + offset) % pool_len];
                match slot.try_lock() {
                    Ok(conn) => return f(&conn),
                    Err(std::sync::TryLockError::Poisoned(p)) => return f(&p.into_inner()),
                    Err(std::sync::TryLockError::WouldBlock) => continue,
                }
            }
            let conn = self.read_pool[start].lock().unwrap_or_else(|e| e.into_inner());
            f(&conn)
        } else {
            let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
            f(&db.conn)
        }
    }

    pub(crate) fn db_lock(&self) -> std::sync::MutexGuard<'_, crate::db::Database> {
        self.db.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub fn db_path(&self) -> PathBuf {
        (*self.db_path).clone()
    }

    pub(crate) fn try_begin_root_scan(&self, root_id: &str) -> Option<RootScanGuard> {
        let mut guard = self.active_scans.lock().ok()?;
        if !guard.insert(root_id.to_string()) {
            return None;
        }
        Some(RootScanGuard {
            active_scans: Arc::clone(&self.active_scans),
            root_id: root_id.to_string(),
        })
    }

    pub fn notify_scheduler(&self) {
        self.scheduler_notify.notify_waiters();
    }

    pub fn scheduler_notified(&self) -> tokio::sync::futures::Notified<'_> {
        self.scheduler_notify.notified()
    }

    pub fn emit_event(&self, method: &str, params: Value) {
        let payload = json!({
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        });
        if let Ok(line) = serde_json::to_string(&payload) {
            let _ = self.event_tx.send(line);
        }
    }

    pub fn request_shutdown(&self) {
        self.shutdown.store(true, Ordering::SeqCst);
    }

    pub fn is_shutting_down(&self) -> bool {
        self.shutdown.load(Ordering::SeqCst)
    }

    pub fn cleanup_on_shutdown(&self) {
        let preview_root = crate::vault_ops::vault_preview_root(&self.db_path());
        if preview_root.is_dir() {
            let _ = std::fs::remove_dir_all(&preview_root);
        }
        let db = self.db_lock();
        let _ = db.conn.execute_batch("PRAGMA optimize;");
    }

    pub fn system_ping(&self) -> Value {
        let db_path = self.db_path();
        #[cfg(target_os = "macos")]
        let coreml_circuit_trips = crate::siglip2::coreml_circuit_trips();
        #[cfg(not(target_os = "macos"))]
        let coreml_circuit_trips = 0u64;
        json!({
            "engine_version": concat!("potagsd/", env!("CARGO_PKG_VERSION")),
            "contract_version": "1.0.0",
            "uptime_sec": self.started.elapsed().as_secs(),
            "db_path": db_path.to_string_lossy(),
            "models_status": crate::model_lifecycle::models_status_json(),
            "coreml_circuit_trips": coreml_circuit_trips
        })
    }

    pub fn default_library_id(&self) -> Result<String> {
        self.with_read_conn(|conn| {
            conn.query_row(
                "SELECT library_id FROM libraries
                 WHERE merge_state = 'active'
                 ORDER BY is_primary DESC, created_at ASC
                 LIMIT 1",
                [],
                |row| row.get::<_, String>(0),
            )
            .optional()?
            .ok_or_else(|| anyhow!("LIBRARY_NOT_FOUND"))
        })
    }

    pub(crate) fn insert_job(
        &self,
        db: &Database,
        library_id: &str,
        kind: &str,
        title: &str,
        total: i64,
        processed: i64,
        status: &str,
    ) -> Result<String> {
        let id = format!("job-{}", uuid());
        let now = Database::now();
        db.conn.execute(
            "INSERT INTO background_jobs(
                job_id, library_id, job_type, title, status, schedule_policy,
                total_items, processed_items, failed_items, current_item_label,
                created_at, updated_at
             ) VALUES(?1, ?2, ?3, ?4, ?5, 'idle_only', ?6, ?7, 0, ?4, ?8, ?8)",
            params![id, library_id, kind, title, status, total, processed, now],
        )?;
        Ok(id)
    }
}

pub(crate) fn uuid() -> String {
    uuid::Uuid::new_v4().to_string()
}

pub(crate) fn asset_json_from_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<Value> {
    Ok(json!({
        "asset_id": row.get::<_, String>(0)?,
        "origin_library_id": row.get::<_, String>(1)?,
        "media_kind": row.get::<_, String>(2)?,
        "primary_filename": row.get::<_, String>(3)?,
        "captured_at": row.get::<_, Option<String>>(4)?,
        "imported_at": row.get::<_, String>(5)?,
        "width": row.get::<_, Option<i64>>(6)?,
        "height": row.get::<_, Option<i64>>(7)?,
        "duration_ms": row.get::<_, Option<i64>>(8)?,
        "location_label": row.get::<_, Option<String>>(9)?,
        "gps_latitude": row.get::<_, Option<f64>>(18)?,
        "gps_longitude": row.get::<_, Option<f64>>(19)?,
        "camera_make": row.get::<_, Option<String>>(10)?,
        "camera_model": row.get::<_, Option<String>>(11)?,
        "thumb_rel_path": row.get::<_, Option<String>>(12)?.filter(|s| !s.is_empty()),
        "is_favorite": row.get::<_, i64>(13)? != 0,
        "rating": row.get::<_, i64>(14)?,
        "ai_provenance_kind": row.get::<_, String>(15)?,
        "is_online": row.get::<_, i64>(16).unwrap_or(1) != 0,
        "hash_state": row.get::<_, String>(17).unwrap_or_else(|_| "pending".into())
    }))
}
