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

    pub fn mount_root(&self, p: LibraryMountRootParams) -> Result<Value> {
        let root_path = Path::new(&p.abs_path).canonicalize().map_err(|_| anyhow!("ROOT_OFFLINE"))?;
        let effective_abs = root_path.to_str().ok_or_else(|| anyhow!("ROOT_OFFLINE"))?;
        let mut stream = scanner::StreamingRootScanner::new(root_path.clone())?;
        let mount = crate::scan_index::register(self,&p,effective_abs,&stream.snapshot.key)?;
        let (root_id,scan_job_id) = (mount.root,mount.job);
        let Some(scan_guard) = mount.guard else {
            return Ok(json!({ "root_id":root_id,"scan_job_id":scan_job_id,"reused":true }));
        };
        let started = Instant::now();
        let mut total_inserted = 0i64;
        while !stream.is_done() {
            let remaining = INITIAL_SYNC_BUDGET.saturating_sub(started.elapsed());
            let batch = stream.next_batch(SCAN_COMMIT_BATCH_SIZE, Some(remaining));
            let done_now = stream.is_done();
            if !batch.is_empty() || done_now {
                let Some(count) = self.commit_mount_batch(&p.library_id, &root_id, &scan_job_id, &batch, &stream, None)? else {
                    break;
                };
                total_inserted += count;
            }
            if done_now || started.elapsed() >= INITIAL_SYNC_BUDGET { break; }
        }
        if !stream.is_done() {
            eprintln!("[potagsd] mount_root continuing in background root={} initial_inserted={}", p.abs_path, total_inserted);
            let (bg_engine, bg_lib_id, bg_root_id, bg_job_id, bg_abs_path) =
                (self.clone(), p.library_id.clone(), root_id.clone(), scan_job_id.clone(), p.abs_path.clone());
            std::thread::spawn(move || {
                let _guard = scan_guard;
                let mut bg_total = total_inserted;
                while !stream.is_done() {
                    let root_alive = {
                        let db = bg_engine.db.lock().unwrap();
                        row_exists(&db.conn, "SELECT 1 FROM watch_roots WHERE root_id = ?1", &bg_root_id).unwrap_or(false)
                    };
                    if !root_alive { break; }
                    let batch = stream.next_batch(SCAN_COMMIT_BATCH_SIZE, None);
                    match bg_engine.commit_mount_batch(&bg_lib_id, &bg_root_id, &bg_job_id, &batch, &stream, None) {
                        Ok(Some(added)) => bg_total += added,
                        Ok(None) => break,
                        Err(err) => {
                            eprintln!("[potagsd] background scan batch failed root={bg_abs_path}: {err:#}");
                            let db = bg_engine.db.lock().unwrap();
                            let _ = db.conn.execute(
                                "UPDATE background_jobs SET status = 'failed', error_message = ?1, updated_at = ?2 WHERE job_id = ?3",
                                params![format!("{err:#}"), Database::now(), bg_job_id],
                            );
                            break;
                        }
                    }
                }
                eprintln!("[potagsd] background scan finished root={bg_abs_path} total_inserted={bg_total}");
            });
        }
        Ok(json!({ "root_id": root_id, "scan_job_id": scan_job_id }))
    }

    fn commit_mount_batch(
        &self,
        library_id: &str,
        root_id: &str,
        scan_job_id: &str,
        batch: &[scanner::ScannedFile],
        stream: &scanner::StreamingRootScanner,
        recovery: Option<&crate::job_checkpoints::ScanCheckpointCursor>,
    ) -> Result<Option<i64>> {
        let finished = stream.is_done();
        stream.check_online()?;
        let mut db = self.db.lock().unwrap();
        let now = Database::now();
        // 持锁后再次确认 watch_root 仍存在，避免扫盘读盘间隙目录被解绑后撞 FOREIGN KEY constraint failed
        if recovery.is_none() && !row_exists(&db.conn, "SELECT 1 FROM watch_roots WHERE root_id = ?1", root_id)? {
            let _ = db.conn.execute(
                "UPDATE background_jobs SET status = 'completed', current_item_label = '目录已解绑，扫描终止', updated_at = ?1 WHERE job_id = ?2",
                params![now, scan_job_id],
            );
            return Ok(None);
        }
        let tx = db.conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        if let Some(cursor) = recovery {
            if !crate::job_checkpoints::scan_can_resume(&tx, library_id, cursor, &stream.snapshot.key)? {
                return Ok(None);
            }
        }
        let count = if batch.is_empty() {
            0
        } else {
            scanner::insert_scanned(&tx, library_id, root_id, batch)? as i64
        };
        if finished {
                if !stream.incomplete {
                stream.snapshot.save(&tx, library_id, root_id)?;
                tx.execute(
                    "UPDATE watch_roots SET last_scanned_at = ?1 WHERE root_id = ?2",
                    params![now, root_id],
                )?;
            }
            // 同库另一个目录刚完成扫描时，不能清掉本任务之外的断点。
            tx.execute(
                "DELETE FROM job_checkpoints WHERE library_id = ?1 AND job_type = 'quick_scan'
                   AND CASE WHEN json_valid(cursor_json) THEN json_extract(cursor_json, '$.scan_job_id') END = ?2",
                params![library_id, scan_job_id],
            )?;
            tx.execute(
                "UPDATE background_jobs
                 SET total_items = total_items + ?1,
                     processed_items = processed_items + ?1,
                     status = CASE WHEN ?4 THEN 'failed' ELSE 'completed' END,
                     error_message = CASE WHEN ?4 THEN '部分文件无法读取，将在下次扫描时重试' ELSE NULL END,
                     current_item_label = '快速扫描入库',
                     updated_at = ?2
                 WHERE job_id = ?3",
                params![count, now, scan_job_id,stream.incomplete],
            )?;
        } else {
            let label = batch
                .last()
                .map(|f| f.rel_path.as_str())
                .unwrap_or("正在扫描目录");
            tx.execute(
                "UPDATE background_jobs
                 SET total_items = total_items + ?1,
                     processed_items = processed_items + ?1,
                     status = 'running',
                     current_item_label = ?2,
                     updated_at = ?3
                 WHERE job_id = ?4",
                params![count, label, now, scan_job_id],
            )?;
            let root_abs: String = tx.query_row(
                "SELECT abs_path FROM watch_roots WHERE root_id = ?1", [root_id], |r| r.get(0),
            )?;
            let cursor = crate::job_checkpoints::ScanCheckpointCursor {
                root_id: root_id.to_string(),
                abs_path: root_abs,
                scan_job_id: scan_job_id.to_string(),
                remaining_dirs: stream.remaining_dirs(),
            };
            // 进度、资产和断点必须同时落库；断点写入失败时整批回滚。
            let cursor_str = serde_json::to_string(&cursor)?;
            let (proc_now, tot_now): (i64, i64) = tx.query_row(
                "SELECT processed_items, total_items FROM background_jobs WHERE job_id = ?1",
                [scan_job_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )?;
            crate::job_checkpoints::save_checkpoint(
                &tx, library_id, "quick_scan", "scanning", &cursor_str, proc_now, tot_now,
            )?;
        }
        tx.commit()?;
        for (kind, title) in [
            ("blake3_hash", "BLAKE3 指纹校验"),
            ("thumbnail_gen", "离线缩略图生成"),
            ("ai_provenance", "AI 来源与 C2PA 识别"),
            ("ocr_extract", "OCR 文字提取"),
        ] {
            self.enqueue_or_merge_job(&db, library_id, kind, title, count)?;
        }
        #[cfg(target_os = "macos")]
        if crate::siglip2::vision_available() {
            self.enqueue_or_merge_job(&db, library_id, "semantic_embed", "SigLIP2 开放语义向量", count)?;
        }
        Ok(Some(count))
    }

    fn enqueue_or_merge_job(
        &self,
        db: &crate::db::Database,
        library_id: &str,
        kind: &str,
        title: &str,
        delta: i64,
    ) -> Result<()> {
        if delta <= 0 {
            return Ok(());
        }
        let now = Database::now();
        let updated = db.conn.execute(
            "UPDATE background_jobs
             SET total_items = total_items + ?1,
                 status = CASE WHEN status IN ('completed', 'failed') THEN 'queued' ELSE status END,
                 updated_at = ?2
             WHERE job_id = (
                 SELECT job_id FROM background_jobs
                 WHERE library_id = ?3 AND job_type = ?4 AND status IN ('queued', 'running', 'paused', 'completed', 'failed')
                 ORDER BY created_at LIMIT 1
             )",
            params![delta, now, library_id, kind],
        )?;
        if updated == 0 {
            self.insert_job(db, library_id, kind, title, delta, 0, "queued")?;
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
        let mut stream = scanner::StreamingRootScanner::from_dirs(root_path.to_path_buf(), dirs)?;
        if stream.snapshot.key != identity {
            return Ok(false);
        }
        let bg_engine = self.clone();
        let bg_lib_id = library_id.to_string();
        std::thread::spawn(move || {
            let _guard = scan_guard;
            while !stream.is_done() {
                let batch = stream.next_batch(SCAN_COMMIT_BATCH_SIZE, None);
                match bg_engine.commit_mount_batch(
                    &bg_lib_id, &cursor.root_id, &cursor.scan_job_id, &batch, &stream, Some(&cursor),
                ) {
                    Ok(Some(_)) => (),
                    Ok(None) => break,
                    Err(err) => {
                        // 断连保留 scanning 断点，下轮检测到原盘时自动恢复。其他错误显式等待重试。
                        if err.to_string() != "ROOT_OFFLINE" {
                            if let Ok(mut db) = bg_engine.db.lock() {
                                let _ = crate::job_checkpoints::fail_resumed_scan(
                                    &mut db.conn, &bg_lib_id, &cursor, &identity,
                                );
                            }
                        }
                        break;
                    }
                }
            }
        });
        Ok(true)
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
