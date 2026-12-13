//! A correction edits only the local catalog. Files, sidecars, source EXIF and
//! export metadata are untouched. One active adjustment per logical photo
//! prevents cumulative shifts and makes a batch undo atomic.
use crate::clock_preview::{build, Request};
use crate::db::Database;
use crate::engine::{uuid, Engine};
use anyhow::{ensure, Result};
use rusqlite::{params, Connection};
use serde::Deserialize;
use serde_json::{json, Value};
use std::collections::HashSet;

#[derive(Deserialize)]
pub(crate) struct Apply {
    request: Request,
    preview_token: String,
    asset_ids: Vec<String>,
    #[serde(default)]
    confirm_device: bool,
    #[serde(default)]
    confirm_timezone: bool,
}

#[derive(Deserialize)]
pub(crate) struct Undo {
    library_id: String,
    batch_id: String,
}

#[derive(Deserialize)]
pub(crate) struct History {
    library_id: String,
    #[serde(default)]
    include_projection: bool,
}

fn active(conn: &Connection, library: &str) -> Result<()> {
    let found: bool = conn.query_row(
        "SELECT EXISTS(SELECT 1 FROM libraries WHERE library_id = ?1 AND merge_state = 'active')",
        [library],
        |r| r.get(0),
    )?;
    ensure!(found, "LIBRARY_NOT_FOUND");
    Ok(())
}

impl Engine {
    pub(crate) fn clock_preview(&self, p: Request) -> Result<Value> {
        let mut db = self.db.lock().unwrap();
        let tx = db.tx()?;
        active(&tx, &p.library_id)?;
        Ok(serde_json::to_value(build(&tx, &p)?)?)
    }

    pub(crate) fn clock_apply(&self, p: Apply) -> Result<Value> {
        let selected: HashSet<&str> = p.asset_ids.iter().map(String::as_str).collect();
        ensure!(
            selected.len() == p.asset_ids.len() && (1..=5000).contains(&selected.len()),
            "INVALID_PARAMS"
        );
        let mut db = self.db.lock().unwrap();
        let tx = db.tx()?;
        let lib = &p.request.library_id;
        active(&tx, lib)?;
        let plan = build(&tx, &p.request)?;
        ensure!(
            p.preview_token == plan.token,
            "对时：照片或参数已变化，请重新预览"
        );
        ensure!(
            !plan.needs_zone_confirmation || p.confirm_timezone,
            "对时：请先确认无时区照片的 UTC 偏移"
        );
        ensure!(
            !plan.needs_device_confirmation || p.confirm_device,
            "对时：请确认所选照片均来自同一台设备"
        );
        ensure!(
            selected.contains(plan.target_id.as_str()),
            "对时：必须包含选中的校准照片"
        );
        let rows: Vec<_> = plan
            .items
            .iter()
            .filter(|x| selected.contains(x.asset_id.as_str()))
            .collect();
        ensure!(rows.len() == selected.len(), "对时：不能添加范围外的照片");
        let batch_id = uuid();
        let now = Database::now();
        {
            let mut record = tx.prepare(
                "INSERT INTO clock_adjustments
                 (asset_id,library_id,batch_id,batch_size,original_at,corrected_at,offset_ms,created_at)
                 VALUES(?1,?2,?3,?4,?5,?6,?7,?8)")?;
            let mut set_time = tx.prepare(
                "UPDATE logical_assets SET captured_at=?3, updated_at=?4
                 WHERE asset_id=?1 AND origin_library_id=?2 AND captured_at=?5
                 AND is_deleted=0 AND vault_state='none'",
            )?;
            for row in &rows {
                record.execute(params![
                    row.asset_id,
                    lib,
                    batch_id,
                    rows.len() as i64,
                    row.original_at,
                    row.catalog_at,
                    plan.offset_ms,
                    now
                ])?;
                ensure!(
                    set_time.execute(params![
                        row.asset_id,
                        lib,
                        row.catalog_at,
                        now,
                        row.original_at
                    ])? == 1,
                    "MERGE_CONFLICT"
                );
            }
        }
        tx.commit()?;
        Ok(json!({"batch_id":batch_id, "count":rows.len()}))
    }

    pub(crate) fn clock_undo(&self, p: Undo) -> Result<Value> {
        let mut db = self.db.lock().unwrap();
        let tx = db.tx()?;
        active(&tx, &p.library_id)?;
        let expected: i64 = tx.query_row(
            "SELECT COALESCE(MAX(batch_size),0) FROM clock_adjustments WHERE library_id=?1 AND batch_id=?2",
            params![p.library_id, p.batch_id], |r| r.get(0))?;
        ensure!(expected > 0, "对时：这次校准已撤销或不存在");
        let changed = tx.execute(
            "UPDATE logical_assets AS a SET captured_at=c.original_at, updated_at=?3
             FROM clock_adjustments c
             WHERE c.library_id=?1 AND c.batch_id=?2 AND a.asset_id=c.asset_id
               AND a.origin_library_id=c.library_id AND a.is_deleted=0
               AND a.vault_state='none' AND a.captured_at=c.corrected_at",
            params![p.library_id, p.batch_id, Database::now()],
        )?;
        ensure!(
            changed as i64 == expected,
            "对时：部分记录已变更，未撤销任何照片"
        );
        tx.execute(
            "DELETE FROM clock_adjustments WHERE library_id=?1 AND batch_id=?2",
            params![p.library_id, p.batch_id],
        )?;
        tx.commit()?;
        Ok(json!({"batch_id":p.batch_id, "count":changed}))
    }

    pub(crate) fn clock_history(&self, p: History) -> Result<Value> {
        let mut db = self.db.lock().unwrap();
        let tx = db.tx()?;
        active(&tx, &p.library_id)?;
        // Never reveal a hidden photo in the history or return its local path.
        let batches = crate::query_ops::collect_json(&tx,
            "SELECT c.batch_id, c.offset_ms, c.created_at, a.camera_model, COUNT(*)
             FROM clock_adjustments c JOIN logical_assets a ON a.asset_id=c.asset_id
             WHERE c.library_id=?1 AND a.origin_library_id=?1 AND a.is_deleted=0 AND a.vault_state='none'
             GROUP BY c.batch_id HAVING COUNT(*)=MAX(c.batch_size)
             ORDER BY c.created_at DESC, c.batch_id",
            [&p.library_id], |r| Ok(json!({
                "batch_id": r.get::<_, String>(0)?, "offset_ms": r.get::<_, i64>(1)?,
                "created_at": r.get::<_, String>(2)?, "model": r.get::<_, String>(3)?,
                "count": r.get::<_, i64>(4)?
            })))?;
        let changes = if p.include_projection {
            crate::query_ops::collect_json(&tx,
                "SELECT rtrim(r.abs_path,'/') || '/' || f.rel_path AS path, f.byte_size, c.corrected_at, a.camera_model
                 FROM clock_adjustments c
                 JOIN logical_assets a ON a.asset_id=c.asset_id
                 JOIN file_instances f ON f.asset_id=c.asset_id AND f.role='primary'
                 JOIN watch_roots r ON r.root_id=f.watch_root_id
                 WHERE c.library_id=?1 AND a.origin_library_id=?1 AND r.library_id=?1
                   AND a.is_deleted=0 AND a.vault_state='none' AND a.captured_at=c.corrected_at
                 GROUP BY path HAVING COUNT(*)=1",
                [&p.library_id], |r| Ok(json!({
                    "path": r.get::<_, String>(0)?, "byte_size": r.get::<_, i64>(1)?,
                    "captured_at": r.get::<_, String>(2)?, "model": r.get::<_, String>(3)?
                })))?
        } else {
            Vec::new()
        };
        Ok(json!({"batches": batches, "changes": changes}))
    }
}
