//! Root-local checkpoints. No filesystem I/O under the engine's SQLite mutex.
use crate::{engine::Engine, scan_events::Cursor, scanner::mtime_ns};
use anyhow::{ensure, Result};
use rusqlite::{params, OptionalExtension, Transaction};
use std::{
    collections::HashSet,
    fs,
    path::{Component, Path},
};

pub(crate) fn identity(path: &Path, meta: &fs::Metadata) -> String {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if meta.ino() != 0 {
            return format!("{}:{}", meta.dev(), meta.ino());
        }
    }
    let _ = meta;
    // Paths are children of the canonical root. Never follow a symlink here.
    format!("path:{}", path.display())
}

pub(crate) fn root_key(path: &Path) -> Option<String> {
    let meta = fs::symlink_metadata(path).ok()?;
    if !meta.is_dir() {
        return None;
    }
    #[cfg(target_os = "macos")]
    if let Some(id) = crate::scan_events::volume_id(path) {
        use std::os::unix::fs::MetadataExt;
        return Some(format!("volume:{id}:{}", meta.ino()));
    }
    Some(identity(path, &meta))
}

pub(crate) fn safe_relative(s: &str) -> bool {
    Path::new(s)
        .components()
        .all(|c| matches!(c, Component::Normal(_)))
}

struct Directory {
    rel: String,
    key: String,
    mtime: i64,
}

impl Directory {
    fn matches(&self, root: &Path) -> bool {
        if !safe_relative(&self.rel) {
            return false;
        }
        let dir = root.join(&self.rel);
        let Ok(meta) = fs::symlink_metadata(&dir) else {
            return false;
        };
        meta.is_dir() && self.mtime != 0 && mtime_ns(&meta) == self.mtime && identity(&dir, &meta) == self.key
    }
}

pub(crate) struct Snapshot {
    pub key: String,
    cursor: Cursor,
    directories: Vec<Directory>,
    visited: HashSet<String>,
}

impl Snapshot {
    pub fn new(root: &Path) -> Result<Self> {
        let key = root_key(root).ok_or_else(|| anyhow::anyhow!("ROOT_OFFLINE"))?;
        Ok(Self {
            key,
            cursor: Cursor::capture(root),
            directories: vec![],
            visited: HashSet::new(),
        })
    }

    // Record before enumerating: a concurrent directory edit will differ on next poll.
    pub fn visit(&mut self, root: &Path, path: &Path) -> Result<bool> {
        let meta = fs::symlink_metadata(path)?;
        ensure!(meta.is_dir(), "directory changed during scan");
        let key = identity(path, &meta);
        if !self.visited.insert(key.clone()) {
            return Ok(false);
        }
        let rel = path
            .strip_prefix(root)?
            .to_str()
            .ok_or_else(|| anyhow::anyhow!("invalid directory name"))?
            .to_owned();
        self.directories.push(Directory {
            rel,
            key,
            mtime: mtime_ns(&meta),
        });
        Ok(true)
    }

    pub fn check_online(&self, root: &Path) -> Result<()> {
        ensure!(root_key(root).as_ref() == Some(&self.key), "ROOT_OFFLINE");
        Ok(())
    }

    pub fn save(&self, tx: &Transaction<'_>, lib: &str, rid: &str) -> Result<()> {
        tx.execute(
            "INSERT INTO scan_roots(root_id, library_id, identity) VALUES(?1,?2,?3)
             ON CONFLICT(root_id) DO NOTHING",
            params![rid, lib, self.key],
        )?;
        tx.execute("DELETE FROM scan_directories WHERE root_id=?1", [rid])?;
        let mut save = tx.prepare_cached(
            "INSERT INTO scan_directories(root_id,rel_path,identity,mtime_ns) VALUES(?1,?2,?3,?4)",
        )?;
        for d in &self.directories {
            save.execute(params![rid, d.rel, d.key, d.mtime])?;
        }
        tx.execute(
            "INSERT OR REPLACE INTO scan_events(root_id, stream_uuid, event_id, verified_at)
             VALUES(?1, ?2, ?3, ?4)",
            params![
                rid,
                self.cursor.stream,
                self.cursor.id,
                chrono::Utc::now().timestamp()
            ],
        )?;
        Ok(())
    }

    // The fast path touches O(directories) metadata only. A directory's mtime
    // cannot observe in-place edits to its children: consult historical events,
    // and also reconcile periodically, even on volumes without an event journal.
    pub fn unchanged(&self, engine: &Engine, root: &Path, rid: &str) -> Result<bool> {
        let (stream, id, dirs) = {
            let db = engine.db.lock().unwrap();
            let checkpoint: Option<(String, i64, i64)> = db
                .conn
                .query_row(
                    "SELECT stream_uuid, event_id, verified_at FROM scan_events
                 WHERE root_id=?1 AND pending_flags=0",
                    [rid],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()?;
            let Some((stream, id, verified_at)) = checkpoint else {
                return Ok(false);
            };
            let lifetime = if stream.is_empty() { 15 * 60 } else { 24 * 60 * 60 };
            if !(0..lifetime).contains(&chrono::Utc::now().timestamp().saturating_sub(verified_at)) {
                return Ok(false);
            }
            let mut stmt = db.conn.prepare_cached(
                "SELECT rel_path,identity,mtime_ns FROM scan_directories WHERE root_id=?1 ORDER BY rel_path",
            )?;
            let dirs = stmt
                .query_map([rid], |r| {
                    Ok(Directory {
                        rel: r.get(0)?,
                        key: r.get(1)?,
                        mtime: r.get(2)?,
                    })
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;
            (stream, id, dirs)
        };
        if !dirs.first().is_some_and(|d| d.rel.is_empty()) || !dirs.iter().all(|d| d.matches(root)) {
            return Ok(false);
        }
        let flags = self.cursor.changes_since(root, &stream, id);
        if flags != 0 || id != self.cursor.id {
            let db = engine.db.lock().unwrap();
            // Dirty is durable until the walk commits. A failed or interrupted
            // replay must not consume the only hint for an in-place edit.
            db.conn.execute(
                "UPDATE scan_events SET pending_flags=?1,
                 event_id=CASE WHEN ?1=0 THEN ?2 ELSE event_id END
                 WHERE root_id=?3 AND event_id=?4 AND pending_flags=0",
                params![i64::from(flags), self.cursor.id, rid, id],
            )?;
        }
        Ok(flags == 0)
    }
}
