use crate::db::Database;
use crate::engine::{uuid, Engine};
use crate::models::{LibraryCreateParams, LibraryMountRootParams};
use crate::scanner;
use crate::text_index::tokenize;
use anyhow::{anyhow, Result};
use rusqlite::types::{Value as SqlValue, ValueRef};
use rusqlite::{params, params_from_iter, Connection, OptionalExtension, ToSql};
use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::path::Path;
use std::time::{Duration, Instant};

const INITIAL_SYNC_BUDGET: Duration = Duration::from_secs(2);
const SCAN_COMMIT_BATCH_SIZE: usize = 200;

pub(crate) type JsonMap = Map<String, Value>;

impl Engine {
    pub fn library_create(&self, p: LibraryCreateParams) -> Result<Value> {
        let library_id = format!("lib-{}", uuid());
        self.db.lock().unwrap().insert_library(&library_id, &p.name)?;
        let mut root_ids = Vec::with_capacity(p.initial_root_paths.len());
        let mut job_id = None;
        for abs_path in p.initial_root_paths {
            let res = self.mount_root(LibraryMountRootParams {
                library_id: library_id.clone(),
                abs_path,
                display_name: None,
                auto_ingest_new: Some(true),
            })?;
            let root = res["root_id"].as_str().unwrap_or_default().to_string();
            if !root_ids.contains(&root) { root_ids.push(root); }
            job_id = res["scan_job_id"].as_str().map(str::to_string);
        }
        let scan_job = match job_id {
            Some(id) => id,
            None => {
                let db = self.db.lock().unwrap();
                self.insert_job(&db, &library_id, "quick_scan", "初始扫描", 0, 0, "completed")?
            }
        };
        Ok(json!({
            "library_id": library_id,
            "watch_root_ids": root_ids,
            "initial_scan_job_id": scan_job
        }))
    }

    pub fn library_rename(&self, p: Value) -> Result<Value> {
        let library_id = p.get("library_id").and_then(Value::as_str).map(str::trim)
            .filter(|s| !s.is_empty()).ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
        let name = p.get("name").and_then(Value::as_str).map(str::trim)
            .filter(|s| !s.is_empty() && s.chars().count() <= 128 && !s.chars().any(char::is_control))
            .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
        let now = Database::now();
        let db = self.db.lock().unwrap_or_else(|e| e.into_inner());
        let changed = db.conn.execute(
            "UPDATE libraries SET name = ?1, updated_at = ?2 WHERE library_id = ?3",
            params![name, now, library_id],
        )?;
        if changed == 0 { return Err(anyhow!("LIBRARY_NOT_FOUND")); }
        db.conn.query_row(
            "SELECT l.library_id, l.name, l.is_primary, l.merge_state, l.created_at, l.updated_at,
                    (SELECT COUNT(*) FROM logical_assets a
                     WHERE a.origin_library_id = l.library_id AND a.is_deleted = 0 AND a.vault_state = 'none'),
                    (SELECT COUNT(*) FROM watch_roots r WHERE r.library_id = l.library_id)
             FROM libraries l WHERE l.library_id = ?1",
            [library_id],
            |r| Ok(json!({
                "library_id": r.get::<_, String>(0)?, "name": r.get::<_, String>(1)?,
                "is_primary": r.get::<_, i64>(2)? != 0, "merge_state": r.get::<_, String>(3)?,
                "created_at": r.get::<_, String>(4)?, "updated_at": r.get::<_, String>(5)?,
                "asset_count": r.get::<_, i64>(6)?, "root_count": r.get::<_, i64>(7)?,
            })),
        ).map_err(Into::into)
    }

    pub fn mount_root(&self, p: LibraryMountRootParams) -> Result<Value> {
        let root_path = Path::new(&p.abs_path).canonicalize().map_err(|_| anyhow!("ROOT_OFFLINE"))?;
        let effective_abs = root_path.to_str().ok_or_else(|| anyhow!("ROOT_OFFLINE"))?;
        let mut stream = scanner::StreamingRootScanner::new(root_path.clone())?;
        let mount = crate::scan_index::register(self,&p,effective_abs,&stream.snapshot.key)?;
        let (root_id,scan_job_id) = (mount.root,mount.job);
        let Some(scan_guard) = mount.guard else {
            return Ok(json!({ "root_id":root_id,"scan_job_id":scan_job_id,"reused":true }));
        };
        let cursor = crate::job_checkpoints::ScanCheckpointCursor {
            root_id: root_id.clone(),
            abs_path: effective_abs.to_owned(),
            scan_job_id: scan_job_id.clone(),
            remaining_dirs: vec![effective_abs.to_owned()],
        };
        let reply = json!({ "root_id": root_id, "scan_job_id": scan_job_id });
        if !self.with_read_conn(|conn| {
            crate::job_checkpoints::scan_can_resume(conn, &p.library_id, &cursor, &stream.snapshot.key)
        })? {
            return Ok(reply);
        }
        let started = Instant::now();
        let mut total_inserted = 0i64;
        while !stream.is_done() {
            let remaining = INITIAL_SYNC_BUDGET.saturating_sub(started.elapsed());
            let batch = stream.next_batch(SCAN_COMMIT_BATCH_SIZE, Some(remaining));
            let done_now = stream.is_done();
            if !batch.is_empty() || done_now {
                match self.commit_mount_batch(&p.library_id, &cursor, &batch, &stream, true) {
                    Ok(Some(count)) => total_inserted += count,
                    Ok(None) => return Ok(reply),
                    Err(err) if err.to_string() == "ROOT_OFFLINE" => return Ok(reply),
                    Err(err) => {
                        let mut db = self.db.lock().unwrap();
                        crate::job_checkpoints::fail_resumed_scan(
                            &mut db.conn, &p.library_id, &cursor, &stream.snapshot.key,
                        )?;
                        return Err(err);
                    }
                }
            }
            if done_now || started.elapsed() >= INITIAL_SYNC_BUDGET { break; }
        }
        if !stream.is_done() {
            eprintln!("[potagsd] mount_root continuing in background root={} initial_inserted={}", p.abs_path, total_inserted);
            self.spawn_scan_worker(p.library_id, cursor, stream, scan_guard, true);
        }
        Ok(reply)
    }

    fn commit_mount_batch(
        &self,
        library_id: &str,
        scan: &crate::job_checkpoints::ScanCheckpointCursor,
        batch: &[scanner::ScannedFile],
        stream: &scanner::StreamingRootScanner,
        initial_walk: bool,
    ) -> Result<Option<i64>> {
        let finished = stream.is_done();
        stream.check_online()?;
        let mut db = self.db.lock().unwrap();
        let now = Database::now();
        let tx = db.conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        // Recheck status, root identity, and the cursor under the write lock after reading disk.
        if !crate::job_checkpoints::scan_can_resume(&tx, library_id, scan, &stream.snapshot.key)? {
            return Ok(None);
        }
        let root_id = &scan.root_id;
        let scan_job_id = &scan.scan_job_id;
        let count = if batch.is_empty() {
            0
        } else {
            scanner::insert_scanned(&tx, library_id, root_id, batch)? as i64
        };
        if finished && !stream.incomplete {
            if initial_walk {
                stream.snapshot.save(&tx, library_id, root_id)?;
            } else {
                // Resumed quick scans only insert new files. Force the next incremental
                // scan to reconcile changes to already indexed files before caching it.
                tx.execute("DELETE FROM scan_events WHERE root_id = ?1", [root_id])?;
            }
            tx.execute(
                "UPDATE watch_roots SET last_scanned_at = ?1 WHERE root_id = ?2",
                params![now, root_id],
            )?;
            crate::job_checkpoints::clear_scan_checkpoint(&tx, library_id, scan_job_id)?;
        }
        let (status, error, label) = if finished {
            if stream.incomplete {
                ("failed", Some("部分文件无法读取，请重试扫描"), "快速扫描入库")
            } else {
                ("completed", None, "快速扫描入库")
            }
        } else {
            let label = batch
                .last()
                .map(|f| f.rel_path.as_str())
                .unwrap_or("正在扫描目录");
            ("running", None, label)
        };
        tx.execute(
            "UPDATE background_jobs
             SET total_items = total_items + ?1, processed_items = processed_items + ?1,
                 status = ?2, error_message = ?3, current_item_label = ?4, updated_at = ?5
             WHERE job_id = ?6",
            params![count, status, error, label, now, scan_job_id],
        )?;
        if !finished || stream.incomplete {
            let root_abs: String = tx.query_row(
                "SELECT abs_path FROM watch_roots WHERE root_id = ?1", [root_id], |r| r.get(0),
            )?;
            // An incomplete scan must revisit the same root, including dirs already passed.
            // Keep this fallback before the final batch too so a restart cannot skip the error.
            let remaining_dirs = if stream.incomplete {
                vec![root_abs.clone()]
            } else {
                stream.remaining_dirs()
            };
            let cursor = crate::job_checkpoints::ScanCheckpointCursor {
                root_id: root_id.to_string(),
                abs_path: root_abs,
                scan_job_id: scan_job_id.to_string(),
                remaining_dirs,
            };
            // 进度、资产和断点必须同时落库；断点写入失败时整批回滚。
            let (proc_now, tot_now): (i64, i64) = tx.query_row(
                "SELECT processed_items, total_items FROM background_jobs WHERE job_id = ?1",
                [scan_job_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )?;
            let phase = if finished { "failed" } else { "scanning" };
            crate::job_checkpoints::save_scan_checkpoint(
                &tx, library_id, phase, &cursor, proc_now, tot_now,
            )?;
        }
        if count > 0 || (finished && !stream.incomplete) {
            let active_total: Option<i64> = if finished && !stream.incomplete {
                Some(tx.query_row(
                    "SELECT COUNT(DISTINCT a.asset_id)
                     FROM logical_assets a
                     JOIN file_instances f ON f.asset_id = a.asset_id
                     JOIN watch_roots r ON r.root_id = f.watch_root_id
                     WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
                       AND a.vault_state = 'none' AND a.is_deleted = 0",
                    [library_id],
                    |r| r.get(0),
                )?)
            } else {
                None
            };
            if count > 0 || active_total.is_some_and(|n| n > 0) {
                for (kind, title) in [
                    ("blake3_hash", "BLAKE3 指纹校验"),
                    ("thumbnail_gen", "离线缩略图生成"),
                    ("ai_provenance", "AI 来源与 C2PA 识别"),
                    ("ocr_extract", "OCR 文字提取"),
                ] {
                    Self::enqueue_or_merge_job(&tx, library_id, kind, title, active_total, count, &now)?;
                }
                #[cfg(target_os = "macos")]
                if crate::siglip2::vision_available() {
                    Self::enqueue_or_merge_job(
                        &tx,
                        library_id,
                        "semantic_embed",
                        "SigLIP2 开放语义向量",
                        active_total,
                        count,
                        &now,
                    )?;
                }
            }
        }
        tx.commit()?;
        Ok(Some(count))
    }

    fn enqueue_or_merge_job(
        tx: &rusqlite::Transaction<'_>,
        library_id: &str,
        kind: &str,
        title: &str,
        active_total: Option<i64>,
        delta: i64,
        now: &str,
    ) -> Result<()> {
        let keep_id: Option<String> = tx
            .query_row(
                "SELECT job_id FROM background_jobs
                 WHERE library_id = ?1 AND job_type = ?2
                 ORDER BY created_at DESC, job_id DESC LIMIT 1",
                params![library_id, kind],
                |r| r.get(0),
            )
            .optional()?;
        if let Some(job_id) = keep_id {
            tx.execute(
                "DELETE FROM background_jobs
                 WHERE library_id = ?1 AND job_type = ?2 AND job_id != ?3",
                params![library_id, kind, job_id],
            )?;
            if let Some(total) = active_total {
                tx.execute(
                    "UPDATE background_jobs
                     SET total_items = ?1,
                         processed_items = MIN(processed_items, ?1),
                         status = CASE WHEN status IN ('completed', 'failed') THEN 'queued' ELSE status END,
                         updated_at = ?2
                     WHERE job_id = ?3",
                    params![total.max(0), now, job_id],
                )?;
            } else if delta > 0 {
                tx.execute(
                    "UPDATE background_jobs
                     SET total_items = total_items + ?1,
                         status = CASE WHEN status IN ('completed', 'failed') THEN 'queued' ELSE status END,
                         updated_at = ?2
                     WHERE job_id = ?3",
                    params![delta.max(0), now, job_id],
                )?;
            }
        } else {
            let initial_total = active_total.unwrap_or(delta).max(0);
            let id = format!("job-{}", uuid());
            tx.execute(
                "INSERT INTO background_jobs(
                    job_id, library_id, job_type, title, status, schedule_policy,
                    total_items, processed_items, failed_items, current_item_label,
                    created_at, updated_at
                 ) VALUES(?1, ?2, ?3, ?4, 'queued', 'idle_only', ?5, 0, 0, ?4, ?6, ?6)",
                params![id, library_id, kind, title, initial_total, now],
            )?;
        }
        Ok(())
    }

    /// 从持久化的 `quick_scan` 断点恢复未完成的后台扫描（若目录离线则静默保留断点待重连）。
    pub(crate) fn resume_scan_from_checkpoint(
        &self,
        library_id: &str,
        cursor: crate::job_checkpoints::ScanCheckpointCursor,
    ) -> Result<bool> {
        let Some(scan_guard) = self.try_begin_root_scan(&cursor.root_id) else {
            return Ok(false);
        };
        let root_path = Path::new(&cursor.abs_path);
        let Some(identity) = crate::scan_cache::root_key(root_path) else {
            return Ok(false);
        };
        if !self.with_read_conn(|conn| {
            crate::job_checkpoints::scan_can_resume(conn, library_id, &cursor, &identity)
        })? {
            return Ok(false);
        }
        let dirs: Vec<std::path::PathBuf> = cursor.remaining_dirs.iter().map(Into::into).collect();
        if dirs.iter().any(|p| !p.strip_prefix(root_path).is_ok_and(|rel| {
            rel.components().all(|c| matches!(c, std::path::Component::Normal(_)))
        })) {
            return Ok(false);
        }
        let stream = scanner::StreamingRootScanner::from_dirs(root_path.to_path_buf(), dirs)?;
        if stream.snapshot.key != identity {
            return Ok(false);
        }
        self.spawn_scan_worker(library_id.to_owned(), cursor, stream, scan_guard, false);
        Ok(true)
    }

    fn spawn_scan_worker(
        &self,
        library_id: String,
        cursor: crate::job_checkpoints::ScanCheckpointCursor,
        mut stream: scanner::StreamingRootScanner,
        scan_guard: crate::engine::RootScanGuard,
        initial_walk: bool,
    ) {
        let engine = self.clone();
        std::thread::spawn(move || {
            let _guard = scan_guard;
            while !stream.is_done() {
                let batch = stream.next_batch(SCAN_COMMIT_BATCH_SIZE, None);
                match engine.commit_mount_batch(&library_id, &cursor, &batch, &stream, initial_walk) {
                    Ok(Some(_)) => (),
                    Ok(None) => break,
                    Err(err) => {
                        // Disconnects keep the cursor ready for automatic resume on the same volume.
                        if err.to_string() != "ROOT_OFFLINE" {
                            eprintln!("[potagsd] background scan batch failed: {err:#}");
                            if let Ok(mut db) = engine.db.lock() {
                                let _ = crate::job_checkpoints::fail_resumed_scan(
                                    &mut db.conn, &library_id, &cursor, &stream.snapshot.key,
                                );
                            }
                        }
                        break;
                    }
                }
            }
        });
    }
}

pub(crate) fn row_exists(conn: &Connection, sql: &str, value: &str) -> Result<bool> {
    Ok(conn
        .prepare_cached(sql)?
        .query_row([value], |_| Ok(()))
        .optional()?
        .is_some())
}

pub(crate) fn query_rows(conn: &Connection, sql: &str, p: &[&dyn ToSql]) -> Result<Vec<JsonMap>> {
    let mut stmt = conn.prepare(sql)?;
    let cols: Vec<String> = stmt.column_names().into_iter().map(str::to_string).collect();
    let rows = stmt.query_map(p, |row| {
        cols.iter()
            .enumerate()
            .map(|(i, col)| {
                let val = match row.get_ref(i)? {
                    ValueRef::Null => Value::Null,
                    ValueRef::Integer(n) => Value::from(n),
                    ValueRef::Real(f) => Value::from(f),
                    ValueRef::Text(s) => Value::String(String::from_utf8_lossy(s).into_owned()),
                    ValueRef::Blob(b) => Value::String(hex::encode(b)),
                };
                Ok((col.clone(), val))
            })
            .collect()
    })?;
    Ok(rows.collect::<rusqlite::Result<Vec<_>>>()?)
}

pub(crate) fn insert_rows(
    conn: &Connection,
    table: &str,
    rows: Vec<JsonMap>,
    ov: Option<(&str, &str)>,
) -> Result<()> {
    if rows.is_empty() {
        return Ok(());
    }
    let cols: Vec<String> = conn
        .prepare(&format!("PRAGMA table_info({table})"))?
        .query_map([], |r| r.get::<_, String>(1))?
        .collect::<rusqlite::Result<Vec<_>>>()?
        .into_iter()
        .filter(|c| rows.iter().any(|r| r.contains_key(c)) || ov.is_some_and(|(k, _)| k == c))
        .collect();
    if cols.is_empty() {
        return Ok(());
    }
    let ph = (1..=cols.len())
        .map(|i| format!("?{i}"))
        .collect::<Vec<_>>()
        .join(",");
    let verb = if table == "fts_asset_search" {
        "INSERT"
    } else {
        "INSERT OR IGNORE"
    };
    let mut stmt = conn.prepare(&format!("{verb} INTO {table}({}) VALUES({ph})", cols.join(",")))?;
    for mut row in rows {
        if let Some((k, v)) = ov {
            row.insert(k.into(), json!(v));
        }
        let vals: Vec<SqlValue> = cols
            .iter()
            .map(|c| match row.get(c) {
                None | Some(Value::Null) => SqlValue::Null,
                Some(Value::Bool(b)) => SqlValue::Integer(i64::from(*b)),
                Some(Value::Number(n)) => n
                    .as_i64()
                    .map(SqlValue::Integer)
                    .or_else(|| n.as_f64().map(SqlValue::Real))
                    .unwrap_or(SqlValue::Null),
                Some(Value::String(s)) => SqlValue::Text(s.clone()),
                Some(other) => SqlValue::Text(other.to_string()),
            })
            .collect();
        stmt.execute(params_from_iter(vals))?;
        if table == "fts_asset_search" {
            let aid = str_val(&row, "asset_id");
            if !aid.is_empty() {
                crate::db::fts_upsert_rowid(conn, aid, conn.last_insert_rowid())?;
            }
        }
    }
    Ok(())
}

/// 向全新/已确认不存在的 `asset_id` 写入 FTS5（跳过 `vault_state != 'none'` 私密资产，
/// 且避免在 UNINDEXED `asset_id` 上逐条执行 O(N) DELETE 导致大库合库/拆库/重映射退化为 O(N^2)）。
pub(crate) fn insert_fts_fresh(
    conn: &Connection,
    asset: &JsonMap,
    signals: &[JsonMap],
    tags: &str,
) -> Result<()> {
    let vault = str_val(asset, "vault_state");
    if !vault.is_empty() && vault != "none" {
        return Ok(());
    }
    let asset_id = str_val(asset, "asset_id");
    let join_kind = |kinds: &[&str]| {
        signals
            .iter()
            .filter(|s| kinds.contains(&str_val(s, "signal_type")))
            .map(|s| str_val(s, "text_summary"))
            .filter(|t| !t.is_empty())
            .collect::<Vec<_>>()
            .join(" ")
    };
    conn.prepare_cached(
        "INSERT INTO fts_asset_search(asset_id, primary_filename, location_label, ocr_text, ai_provenance_text, tags_text)
         VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
    )?
    .execute(params![
        asset_id,
        tokenize(str_val(asset, "primary_filename")),
        tokenize(str_val(asset, "location_label")),
        tokenize(&join_kind(&["ocr_text"])),
        tokenize(&join_kind(&["ai_provenance", "c2pa_manifest"])),
        tokenize(tags),
    ])?;
    crate::db::fts_upsert_rowid(conn, asset_id, conn.last_insert_rowid())?;
    Ok(())
}

pub(crate) fn group_by_asset(items: Vec<JsonMap>) -> HashMap<String, Vec<JsonMap>> {
    let mut grouped = HashMap::<String, Vec<JsonMap>>::new();
    for item in items {
        grouped
            .entry(str_val(&item, "asset_id").into())
            .or_default()
            .push(item);
    }
    grouped
}

pub(crate) fn path_name(path: &str) -> &str {
    Path::new(path)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or(path)
}

pub(crate) fn str_val<'a>(map: &'a JsonMap, key: &str) -> &'a str {
    map.get(key).and_then(Value::as_str).unwrap_or("")
}
