//! Opt-in, files-only export. Snapshot first, then run one explicit pass. No
//! watcher writes on reconnect; only a user-initiated resume may start another pass.
mod files;
mod snapshot;

use crate::{db::Database, engine::uuid, export_ops::resolve_alias_chain, Engine};
use anyhow::{anyhow, ensure, Result};
use files::Destination;
use rusqlite::{params, OptionalExtension};
use serde::Deserialize;
use serde_json::{json, Value};
use snapshot::Snapshot;
use std::{collections::BTreeSet, sync::Mutex};

#[derive(Deserialize)]
pub(crate) struct Start {
    library_id: String,
    target_path: String,
    #[serde(default)]
    asset_ids: Vec<String>,
    #[serde(default)]
    source_paths: Vec<String>,
}

#[derive(Deserialize)]
pub(crate) struct Library {
    library_id: String,
}

#[derive(Deserialize)]
pub(crate) struct Task {
    library_id: String,
    export_id: String,
}

// Running is deliberately not durable: after a crash the ledger can always
// be resumed. Reserve a worker before exposing a task to polling clients.
static RUNNING: Mutex<Vec<String>> = Mutex::new(Vec::new());

struct Lease(String);

impl Lease {
    fn acquire(id: &str) -> Result<Self> {
        let mut active = RUNNING.lock().unwrap();
        ensure!(!active.iter().any(|s| s == id), "此任务正在导出");
        active.push(id.to_owned());
        Ok(Self(id.to_owned()))
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        RUNNING.lock().unwrap().retain(|s| s != &self.0);
    }
}

impl Engine {
    pub(crate) fn start_resumable_export(&self, p: Start) -> Result<Value> {
        ensure!(
            p.asset_ids.is_empty() != p.source_paths.is_empty(),
            "INVALID_PARAMS"
        );
        let target = Destination::open(&p.target_path)?;
        target.check_roots(self)?;
        let task = Task {
            library_id: p.library_id,
            export_id: uuid(),
        };
        let lease = Lease::acquire(&task.export_id)?;
        {
            let mut db = self.db.lock().unwrap();
            ensure!(db.library_exists(&task.library_id)?, "LIBRARY_NOT_FOUND");
            let tx = db.tx()?;
            let mut ids = BTreeSet::new();
            for id in p.asset_ids {
                ids.insert(resolve_alias_chain(&tx, &id)?);
            }
            for path in p.source_paths {
                ids.insert(crate::library_tools::asset_id_for_path(
                    &tx,
                    &task.library_id,
                    &path,
                )?);
            }
            tx.execute(
                "INSERT INTO resumable_exports(export_id, library_id, target_path, target_identity, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
                params![task.export_id, task.library_id, target.path, target.identity, Database::now()],
            )?;
            for id in ids {
                let snapshot = Snapshot::capture(&tx, &task.library_id, &id)?;
                tx.execute(
                    "INSERT INTO resumable_export_items(export_id, asset_id, snapshot_json) VALUES (?1, ?2, ?3)",
                    params![task.export_id, id, serde_json::to_string(&snapshot)?],
                )?;
            }
            tx.commit()?;
        }
        self.launch_export(task, lease, target)
    }

    pub(crate) fn resume_export(&self, task: Task) -> Result<Value> {
        let lease = Lease::acquire(&task.export_id)?;
        let (path, identity): (String, String) = self.db.lock().unwrap().conn.query_row(
            "SELECT target_path, target_identity FROM resumable_exports WHERE library_id=?1 AND export_id=?2",
            params![task.library_id, task.export_id], |r| Ok((r.get(0)?, r.get(1)?)),
        ).optional()?.ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
        let target = Destination::open(&path)?;
        ensure!(
            target.identity == identity && target.path == path,
            "导出目标已更换，请重新接入原文件夹"
        );
        target.check_roots(self)?;
        self.launch_export(task, lease, target)
    }

    fn launch_export(&self, task: Task, lease: Lease, target: Destination) -> Result<Value> {
        let engine = self.clone();
        let reply = json!({"export_id": task.export_id});
        // Large video transfers can exceed the Unix socket timeout. Return the
        // durable id now; progress comes from the per-asset ledger below.
        std::thread::Builder::new()
            .name("potags-export".into())
            .spawn(move || {
                let _lease = lease;
                if engine.export_pass(&task, &target).is_err() {
                    eprintln!("[potagsd] 续导任务中断，可手动继续：{}", task.export_id);
                }
            })?;
        Ok(reply)
    }

    fn export_pass(&self, task: &Task, target: &Destination) -> Result<()> {
        // No database lock during source reads, hashing or copying.
        let mut last = String::new();
        loop {
            let row: Option<(String, String)> = self
                .db
                .lock()
                .unwrap()
                .conn
                .query_row(
                    "SELECT asset_id, snapshot_json FROM resumable_export_items
                 WHERE export_id=?1 AND asset_id>?2 AND state!='done' ORDER BY asset_id LIMIT 1",
                    params![task.export_id, last],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            let Some((id, data)) = row else {
                return Ok(());
            };
            last.clone_from(&id);
            let state = match serde_json::from_str::<Snapshot>(&data) {
                Ok(snapshot) => target
                    .publish(self, task, &id, snapshot)
                    .unwrap_or("failed"),
                Err(_) => "failed",
            };
            self.db.lock().unwrap().conn.execute(
                "UPDATE resumable_export_items SET state=?1 WHERE export_id=?2 AND asset_id=?3",
                params![state, task.export_id, id],
            )?;
        }
    }

    pub(crate) fn list_resumable_exports(&self, p: Library) -> Result<Value> {
        let db = self.db.lock().unwrap();
        let mut stmt = db.conn.prepare(
            "SELECT e.export_id, e.target_path, COUNT(*), SUM(i.state='done'), SUM(i.state='offline'),
                    SUM(i.state='changed'), SUM(i.state='conflict'), SUM(i.state='failed')
             FROM resumable_exports e JOIN resumable_export_items i USING(export_id)
             WHERE e.library_id=?1 GROUP BY e.export_id ORDER BY e.created_at DESC",
        )?;
        let items = stmt
            .query_map([p.library_id], |r| {
                let id: String = r.get(0)?;
                Ok(json!({
                    "export_id": id, "target_path": r.get::<_, String>(1)?,
                    "running": RUNNING.lock().unwrap().contains(&id),
                    "total": r.get::<_, i64>(2)?, "done": r.get::<_, i64>(3)?,
                    "offline": r.get::<_, i64>(4)?, "changed": r.get::<_, i64>(5)?,
                    "conflict": r.get::<_, i64>(6)?, "failed": r.get::<_, i64>(7)?,
                }))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(json!({"items": items}))
    }

    pub(crate) fn dismiss_export(&self, task: Task) -> Result<Value> {
        let _lease = Lease::acquire(&task.export_id)?;
        let n = self.db.lock().unwrap().conn.execute(
            "DELETE FROM resumable_exports WHERE library_id=?1 AND export_id=?2",
            params![task.library_id, task.export_id],
        )?;
        ensure!(n == 1, "INVALID_PARAMS");
        Ok(json!({"export_id": task.export_id}))
    }
}
