//! Root-local checkpoints. No filesystem I/O under the engine's SQLite mutex.
use crate::{
    engine::Engine,
    scan_events::{Cursor, DirtyDir, ReplayOutcome},
    scan_index::{self, Known},
    scanner::{self, mtime_ns, ScannedFile},
};
use anyhow::{ensure, Result};
use rusqlite::{params, OptionalExtension, Transaction};
use std::{
    collections::{HashMap, HashSet},
    fs,
    path::{Component, Path, PathBuf},
};
use walkdir::WalkDir;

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

pub(crate) fn is_volatile_fstype(fstype: &str) -> bool {
    matches!(
        fstype.to_ascii_lowercase().as_str(),
        "exfat" | "msdos" | "fat" | "fat32" | "ntfs" | "smbfs" | "afpfs" | "webdav" | "nfs" | "fuse"
    )
}

pub(crate) fn is_volatile_fs(path: &Path) -> bool {
    #[cfg(target_os = "macos")]
    if let Some((fstype, _)) = crate::scan_events::volume_fs_info(path) {
        return is_volatile_fstype(&fstype);
    }
    let _ = path;
    false
}

/// 兼容 ExFAT 等易变 inode 文件系统：
/// - 精确相等始终匹配；
/// - 若当前挂载为 `volpath:{uuid}:{rel}`，允许与旧版 `volume:{uuid}:{ino}` 在同一卷 UUID 下平滑升级，避免误判 ROOT_OFFLINE。
pub(crate) fn root_key_matches(stored: &str, current: &str) -> bool {
    if stored == current {
        return true;
    }
    if let (Some(old_rest), Some(new_rest)) = (stored.strip_prefix("volume:"), current.strip_prefix("volpath:")) {
        if let (Some((old_uuid, _)), Some((new_uuid, _))) = (old_rest.split_once(':'), new_rest.split_once(':')) {
            return !old_uuid.is_empty() && old_uuid.eq_ignore_ascii_case(new_uuid);
        }
    }
    false
}

pub(crate) fn root_key(path: &Path) -> Option<String> {
    let meta = fs::symlink_metadata(path).ok()?;
    if !meta.is_dir() {
        return None;
    }
    #[cfg(target_os = "macos")]
    {
        let fs_info = crate::scan_events::volume_fs_info(path);
        let volatile = fs_info.as_ref().is_some_and(|(ft, _)| is_volatile_fstype(ft));
        let vol_uuid = crate::scan_events::volume_id(path);
        if volatile {
            let rel = fs_info
                .as_ref()
                .and_then(|(_, mnt)| path.strip_prefix(mnt).ok())
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_else(|| path.to_string_lossy().into_owned());
            if let Some(id) = vol_uuid {
                return Some(format!("volpath:{id}:{rel}"));
            }
            let fstype = fs_info.map(|(ft, _)| ft).unwrap_or_else(|| "volatile".into());
            return Some(format!("volatile:{fstype}:{rel}"));
        }
        if let Some(id) = vol_uuid {
            use std::os::unix::fs::MetadataExt;
            return Some(format!("volume:{id}:{}", meta.ino()));
        }
    }
    Some(identity(path, &meta))
}

pub(crate) fn safe_relative(s: &str) -> bool {
    Path::new(s)
        .components()
        .all(|c| matches!(c, Component::Normal(_)))
}

pub(crate) struct Directory {
    rel: String,
    key: String,
    mtime: i64,
}

impl Directory {
    fn matches(&self, root: &Path, volatile_inode: bool) -> bool {
        if !safe_relative(&self.rel) {
            return false;
        }
        let dir = root.join(&self.rel);
        let Ok(meta) = fs::symlink_metadata(&dir) else {
            return false;
        };
        meta.is_dir()
            && self.mtime != 0
            && mtime_ns(&meta) == self.mtime
            && (volatile_inode || identity(&dir, &meta) == self.key)
    }
}

pub(crate) enum ChangePlan {
    Clean,
    Dirty {
        dirs: Vec<DirtyDir>,
        prev_dirs: Vec<Directory>,
    },
    FullScan,
}

pub(crate) fn dir_in_dirty_scope(dir_rel: &str, dirs: &[DirtyDir]) -> bool {
    dirs.iter().any(|d| {
        if d.recursive {
            d.rel.is_empty()
                || dir_rel == d.rel
                || dir_rel
                    .strip_prefix(&d.rel)
                    .is_some_and(|rest| rest.starts_with('/'))
        } else {
            dir_rel == d.rel
        }
    })
}

pub(crate) fn path_in_dirty_scope(rel_file: &str, dirs: &[DirtyDir]) -> bool {
    let parent = Path::new(rel_file)
        .parent()
        .and_then(Path::to_str)
        .unwrap_or("");
    dirs.iter().any(|d| {
        if d.recursive {
            d.rel.is_empty()
                || rel_file == d.rel
                || rel_file
                    .strip_prefix(&d.rel)
                    .is_some_and(|rest| rest.starts_with('/'))
        } else {
            parent == d.rel
        }
    })
}

pub(crate) struct Snapshot {
    pub key: String,
    pub volatile_inode: bool,
    cursor: Cursor,
    directories: Vec<Directory>,
    visited: HashSet<String>,
}

impl Snapshot {
    pub fn new(root: &Path) -> Result<Self> {
        let key = root_key(root).ok_or_else(|| anyhow::anyhow!("ROOT_OFFLINE"))?;
        let volatile_inode = is_volatile_fs(root) || key.starts_with("volpath:") || key.starts_with("volatile:");
        Ok(Self {
            key,
            volatile_inode,
            cursor: Cursor::capture(root),
            directories: vec![],
            visited: HashSet::new(),
        })
    }

    pub fn reset_for_full_scan(&mut self) {
        self.directories.clear();
        self.visited.clear();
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

    fn persist_pending_flags(&self, engine: &Engine, rid: &str, prev_id: i64, flags: u32) -> Result<()> {
        let db = engine.db_lock();
        // Dirty is durable until the walk commits. A failed or interrupted
        // replay must not consume the only hint for an in-place edit.
        db.conn.execute(
            "UPDATE scan_events SET pending_flags=?1,
             event_id=CASE WHEN ?1=0 THEN ?2 ELSE event_id END
             WHERE root_id=?3 AND event_id=?4 AND pending_flags=0",
            params![i64::from(flags), self.cursor.id, rid, prev_id],
        )?;
        Ok(())
    }

    // The fast path touches O(directories) metadata only. A directory's mtime
    // cannot observe in-place edits to its children: consult historical events,
    // and narrow to dirty directories when FSEvents provides a bounded set.
    pub fn plan_changes(&self, engine: &Engine, root: &Path, rid: &str) -> Result<ChangePlan> {
        let Some((stream, id, dirs)) = engine.with_read_conn(|conn| {
            let checkpoint: Option<(String, i64, i64)> = conn
                .query_row(
                    "SELECT stream_uuid, event_id, verified_at FROM scan_events
                     WHERE root_id=?1 AND pending_flags=0",
                    [rid],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()?;
            let Some((stream, id, verified_at)) = checkpoint else {
                return Ok(None);
            };
            let lifetime = if stream.is_empty() { 15 * 60 } else { 24 * 60 * 60 };
            if !(0..lifetime).contains(&chrono::Utc::now().timestamp().saturating_sub(verified_at)) {
                return Ok(None);
            }
            let mut stmt = conn.prepare_cached(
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
            Ok(Some((stream, id, dirs)))
        })? else {
            return Ok(ChangePlan::FullScan);
        };
        if !dirs.first().is_some_and(|d| d.rel.is_empty()) {
            return Ok(ChangePlan::FullScan);
        }
        match self.cursor.replay_since(root, &stream, id) {
            ReplayOutcome::FullScan(flags) => {
                self.persist_pending_flags(engine, rid, id, flags)?;
                Ok(ChangePlan::FullScan)
            }
            ReplayOutcome::Clean => {
                if !dirs.iter().all(|d| d.matches(root, self.volatile_inode)) {
                    return Ok(ChangePlan::FullScan);
                }
                if id != self.cursor.id {
                    self.persist_pending_flags(engine, rid, id, 0)?;
                }
                Ok(ChangePlan::Clean)
            }
            ReplayOutcome::Dirty { flags, dirs: dirty_dirs } => {
                self.persist_pending_flags(engine, rid, id, flags)?;
                if dirs
                    .iter()
                    .filter(|d| !dir_in_dirty_scope(&d.rel, &dirty_dirs))
                    .any(|d| !d.matches(root, self.volatile_inode))
                {
                    return Ok(ChangePlan::FullScan);
                }
                Ok(ChangePlan::Dirty {
                    dirs: dirty_dirs,
                    prev_dirs: dirs,
                })
            }
        }
    }

    /// 仅扫描脏目录集合，保留其余未变更目录的 `(dev, ino)` 与 `mtime_ns` 快照。
    /// 若遇到意外的新增/替换子目录或 `(dev, ino)` 异常，返回 `Ok(None)` 以安全回退至全根扫描。
    pub fn scan_dirty(
        &mut self,
        root: &Path,
        dirty_dirs: &[DirtyDir],
        prev_dirs: &[Directory],
        known: impl Fn(&str, i64, i64, &str) -> bool,
    ) -> Result<Option<(Vec<ScannedFile>, HashMap<String, String>)>> {
        self.directories.clear();
        self.visited.clear();
        let mut prev_dir_keys = HashMap::new();
        for d in prev_dirs {
            if !dir_in_dirty_scope(&d.rel, dirty_dirs) {
                if !self.visited.insert(d.key.clone()) {
                    return Ok(None);
                }
                prev_dir_keys.insert(d.rel.as_str(), d.key.as_str());
                self.directories.push(Directory {
                    rel: d.rel.clone(),
                    key: d.key.clone(),
                    mtime: d.mtime,
                });
            }
        }

        let mut files = Vec::new();
        let mut present_rels = HashMap::new();
        let collect_file = |path: &Path,
                            meta: &fs::Metadata,
                            files: &mut Vec<ScannedFile>,
                            present: &mut HashMap<String, String>|
         -> Result<()> {
            let ext = path.extension().and_then(|v| v.to_str()).unwrap_or("").to_ascii_lowercase();
            if scanner::initial_role(&ext).is_none() {
                return Ok(());
            }
            ensure!(meta.is_file(), "file changed while scanning");
            let rel_path = path
                .strip_prefix(root)?
                .to_str()
                .ok_or_else(|| anyhow::anyhow!("invalid file name"))?
                .to_owned();
            let byte_size = meta.len() as i64;
            let mtime = mtime_ns(meta);
            let key = identity(path, meta);
            let skip = known(&rel_path, byte_size, mtime, &key);
            present.insert(rel_path, key);
            if skip {
                return Ok(());
            }
            let item = scanner::scan_single_file(root, path.to_path_buf())
                .ok_or_else(|| anyhow::anyhow!("file unavailable during scan"))?;
            files.push(item);
            Ok(())
        };

        for dirty in dirty_dirs {
            if !safe_relative(&dirty.rel) {
                return Ok(None);
            }
            let target = if dirty.rel.is_empty() {
                root.to_path_buf()
            } else {
                root.join(&dirty.rel)
            };
            let Ok(meta) = fs::symlink_metadata(&target) else {
                continue;
            };
            if !meta.is_dir() {
                if dirty.rel.is_empty() {
                    return Err(anyhow::anyhow!("ROOT_OFFLINE"));
                }
                continue;
            }
            if dirty.recursive {
                let mut iter = WalkDir::new(&target).follow_links(false).follow_root_links(false).into_iter();
                while let Some(entry) = iter.next() {
                    let entry = entry?;
                    let is_root = entry.path() == root;
                    if !is_root && entry.file_name().to_str().is_some_and(crate::scanner_probe::should_skip_name) {
                        if entry.file_type().is_dir() {
                            iter.skip_current_dir();
                        }
                        continue;
                    }
                    if entry.file_type().is_dir() {
                        if !self.visit(root, entry.path())? {
                            iter.skip_current_dir();
                        }
                        continue;
                    }
                    if !entry.file_type().is_file() {
                        continue;
                    }
                    let fmeta = fs::symlink_metadata(entry.path())?;
                    collect_file(entry.path(), &fmeta, &mut files, &mut present_rels)?;
                }
            } else {
                if !self.visit(root, &target)? {
                    return Ok(None);
                }
                for entry in fs::read_dir(&target)? {
                    let entry = entry?;
                    if entry.file_name().to_str().is_some_and(crate::scanner_probe::should_skip_name) {
                        continue;
                    }
                    let path = entry.path();
                    let fmeta = fs::symlink_metadata(&path)?;
                    if fmeta.is_dir() {
                        let Some(child_rel) = path.strip_prefix(root).ok().and_then(Path::to_str) else {
                            return Ok(None);
                        };
                        if dir_in_dirty_scope(child_rel, dirty_dirs) {
                            continue;
                        }
                        let child_key = identity(&path, &fmeta);
                        if prev_dir_keys.get(child_rel) != Some(&child_key.as_str()) {
                            return Ok(None);
                        }
                        continue;
                    }
                    if !fmeta.is_file() {
                        continue;
                    }
                    collect_file(&path, &fmeta, &mut files, &mut present_rels)?;
                }
            }
        }
        self.check_online(root)?;
        files.sort_by(|a, b| {
            scanner::role_priority(&a.role)
                .cmp(&scanner::role_priority(&b.role))
                .then_with(|| b.captured_at.cmp(&a.captured_at))
                .then_with(|| b.mtime_ns.cmp(&a.mtime_ns))
                .then_with(|| a.rel_path.cmp(&b.rel_path))
        });
        Ok(Some((files, present_rels)))
    }
}

/// 仅对脏目录作用域内的既有文件与别名执行对账，保留其余未变更目录的 `scan_files` / `scan_aliases`。
#[allow(dead_code)]
pub(crate) fn reconcile_dirty(
    tx: &Transaction<'_>,
    lib: &str,
    rid: &str,
    known: &HashMap<String, Known>,
    seen: &HashMap<String, String>,
    changed: &[ScannedFile],
    dirty_dirs: &[DirtyDir],
) -> Result<(usize, usize, usize)> {
    reconcile_dirty_with_hashes(tx, lib, rid, known, seen, changed, dirty_dirs, None)
}

pub(crate) fn reconcile_dirty_with_hashes(
    tx: &Transaction<'_>,
    lib: &str,
    rid: &str,
    known: &HashMap<String, Known>,
    seen: &HashMap<String, String>,
    changed: &[ScannedFile],
    dirty_dirs: &[DirtyDir],
    precomputed: Option<&HashMap<PathBuf, crate::payload_hash::PayloadHash>>,
) -> Result<(usize, usize, usize)> {
    let mut missing = 0;
    let stale_aliases: Vec<String> = {
        let mut stmt = tx.prepare_cached("SELECT rel_path FROM scan_aliases WHERE root_id=?1")?;
        let rows = stmt
            .query_map([rid], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows.into_iter()
            .filter(|rel| path_in_dirty_scope(rel, dirty_dirs))
            .collect()
    };
    for rel in stale_aliases {
        tx.prepare_cached("DELETE FROM scan_aliases WHERE root_id=?1 AND rel_path=?2")?
            .execute(params![rid, rel])?;
    }
    for (rel, old) in known {
        if old.vaulted || !path_in_dirty_scope(rel, dirty_dirs) {
            continue;
        }
        if !seen.contains_key(rel) && !old.missing {
            missing += tx
                .prepare_cached("UPDATE file_instances SET hash_state='missing' WHERE file_id=?1")?
                .execute([&old.id])?;
        } else if old.identity.is_some() && old.identity.as_ref() != seen.get(rel) {
            tx.prepare_cached("DELETE FROM scan_files WHERE file_id=?1")?
                .execute([&old.id])?;
        }
    }
    for (rel, key) in seen {
        if let Some(old) = known.get(rel) {
            if !old.vaulted
                && old.identity.as_ref() != Some(key)
                && scan_index::alias(tx, lib, key, rid, rel)?.is_none()
            {
                scan_index::claim(tx, lib, key, &old.id)?;
            }
        }
    }
    let (recovered, modified) = scan_index::reconcile_changed(tx, known, changed, precomputed)?;
    Ok((missing, recovered, modified))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dirty_scan_updates_only_target_dir_and_skips_unrelated_dirs() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path();
        let dir_clean = root.join("clean");
        let dir_dirty = root.join("dirty");
        let dir_nested = dir_dirty.join("nested");
        let dir_new = dir_dirty.join("added_sub");
        fs::create_dir_all(&dir_clean).unwrap();
        fs::create_dir_all(&dir_nested).unwrap();
        fs::create_dir_all(&dir_new).unwrap();
        fs::write(dir_clean.join("a.jpg"), b"fake-clean").unwrap();
        fs::write(dir_dirty.join("b.jpg"), b"fake-dirty-new").unwrap();
        fs::write(dir_nested.join("c.jpg"), b"fake-nested").unwrap();
        fs::write(dir_new.join("d.jpg"), b"fake-sub-new").unwrap();

        let mut base = Snapshot::new(root).unwrap();
        let (_, base_seen) = scanner::scan_selected(root, &mut base, |_, _, _, _| true).unwrap();
        assert_eq!(base_seen.len(), 4);
        let prev_dirs: Vec<Directory> = base
            .directories
            .iter()
            .map(|d| Directory {
                rel: d.rel.clone(),
                key: d.key.clone(),
                mtime: d.mtime,
            })
            .collect();

        // Non-recursive dirty scan on "dirty" must skip "clean" and "dirty/nested" and "dirty/added_sub"
        let dirty_file_only = vec![DirtyDir {
            rel: "dirty".into(),
            recursive: false,
        }];
        let mut s1 = Snapshot::new(root).unwrap();
        let (files1, seen1) = s1
            .scan_dirty(root, &dirty_file_only, &prev_dirs, |_, _, _, _| false)
            .unwrap()
            .expect("known child dirs should keep dirty scan active");
        assert_eq!(seen1.len(), 1);
        assert!(seen1.contains_key("dirty/b.jpg"));
        assert!(!seen1.contains_key("clean/a.jpg"));
        assert!(!seen1.contains_key("dirty/nested/c.jpg"));
        assert_eq!(files1.len(), 1);

        // Recursive dirty scan on "dirty/added_sub" after deleting it removes only its scope
        fs::remove_dir_all(&dir_new).unwrap();
        let dirty_del_sub = vec![
            DirtyDir {
                rel: "dirty/added_sub".into(),
                recursive: true,
            },
            DirtyDir {
                rel: "dirty".into(),
                recursive: false,
            },
        ];
        let mut s2 = Snapshot::new(root).unwrap();
        let (_, seen2) = s2
            .scan_dirty(root, &dirty_del_sub, &prev_dirs, |_, _, _, _| true)
            .unwrap()
            .expect("deleted recursive dir should succeed");
        assert!(seen2.contains_key("dirty/b.jpg"));
        assert!(!seen2.contains_key("dirty/added_sub/d.jpg"));
        assert!(!s2.directories.iter().any(|d| d.rel == "dirty/added_sub"));
        assert!(s2.directories.iter().any(|d| d.rel == "clean"));

        // Creating an unexpected new subdir under a non-recursive dirty dir safely falls back (None)
        fs::create_dir_all(dir_dirty.join("surprise_sub")).unwrap();
        let mut s3 = Snapshot::new(root).unwrap();
        assert!(s3
            .scan_dirty(root, &dirty_file_only, &prev_dirs, |_, _, _, _| true)
            .unwrap()
            .is_none());
    }

    #[test]
    fn dirty_scope_prefix_boundaries() {
        let non_rec = [DirtyDir {
            rel: "2026/05".into(),
            recursive: false,
        }];
        assert!(path_in_dirty_scope("2026/05/a.jpg", &non_rec));
        assert!(!path_in_dirty_scope("2026/05/sub/b.jpg", &non_rec));
        assert!(!path_in_dirty_scope("2026/050/c.jpg", &non_rec));

        let rec = [DirtyDir {
            rel: "2026/05".into(),
            recursive: true,
        }];
        assert!(path_in_dirty_scope("2026/05/a.jpg", &rec));
        assert!(path_in_dirty_scope("2026/05/sub/b.jpg", &rec));
        assert!(!path_in_dirty_scope("2026/050/c.jpg", &rec));
        assert!(!dir_in_dirty_scope("2026/050", &rec));
        assert!(dir_in_dirty_scope("2026/05/sub", &rec));

        let root_non_rec = [DirtyDir {
            rel: "".into(),
            recursive: false,
        }];
        assert!(path_in_dirty_scope("top.jpg", &root_non_rec));
        assert!(!path_in_dirty_scope("sub/nested.jpg", &root_non_rec));
        assert!(dir_in_dirty_scope("", &root_non_rec));
        assert!(!dir_in_dirty_scope("sub", &root_non_rec));
    }

    #[test]
    fn reconcile_dirty_preserves_clean_dir_aliases_and_tracks_missing() {
        let db = crate::db::Database::open(Path::new(":memory:")).unwrap();
        db.insert_library("lib-1", "test").unwrap();
        let now = crate::db::Database::now();
        db.conn.execute(
            "INSERT INTO watch_roots(root_id,library_id,display_name,abs_path,is_online,auto_ingest_new,created_at)
             VALUES('r1','lib-1','root','/tmp/r',1,1,?1)",
            [&now],
        ).unwrap();
        for (aid, fid, rel, id_key) in [
            ("a-clean", "f-clean", "clean/keep.jpg", "1:10"),
            ("a-dirty", "f-dirty", "dirty/gone.jpg", "1:20"),
        ] {
            db.conn.execute(
                "INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,imported_at,vault_state,updated_at)
                 VALUES(?1,'lib-1','photo',?2,?3,'none',?3)",
                params![aid, rel, now],
            ).unwrap();
            db.conn.execute(
                "INSERT INTO file_instances(file_id,asset_id,watch_root_id,rel_path,role,mime_type,byte_size,mtime_ns,quick_hash,hash_state,created_at)
                 VALUES(?1,?2,'r1',?3,'primary','image/jpeg',100,1,'q','verified',?4)",
                params![fid, aid, rel, now],
            ).unwrap();
            db.conn.execute(
                "INSERT INTO scan_files(library_id,identity,file_id) VALUES('lib-1',?1,?2)",
                params![id_key, fid],
            ).unwrap();
        }
        db.conn.execute(
            "INSERT INTO scan_aliases(root_id,rel_path,file_id) VALUES('r1','clean/link.jpg','f-clean')",
            [],
        ).unwrap();
        db.conn.execute(
            "INSERT INTO scan_aliases(root_id,rel_path,file_id) VALUES('r1','dirty/link.jpg','f-clean')",
            [],
        ).unwrap();

        let existing = scan_index::existing(&db.conn, "r1").unwrap();
        let dirty_dirs = [DirtyDir {
            rel: "dirty".into(),
            recursive: false,
        }];
        let mut conn = db.conn;
        let tx = conn.transaction().unwrap();
        let (missing, recovered, modified) =
            reconcile_dirty(&tx, "lib-1", "r1", &existing, &HashMap::new(), &[], &dirty_dirs).unwrap();
        tx.commit().unwrap();
        assert_eq!((missing, recovered, modified), (1, 0, 0));

        let clean_state: String = conn
            .query_row("SELECT hash_state FROM file_instances WHERE file_id='f-clean'", [], |r| r.get(0))
            .unwrap();
        let dirty_state: String = conn
            .query_row("SELECT hash_state FROM file_instances WHERE file_id='f-dirty'", [], |r| r.get(0))
            .unwrap();
        let clean_alias: i64 = conn
            .query_row("SELECT COUNT(*) FROM scan_aliases WHERE rel_path='clean/link.jpg'", [], |r| r.get(0))
            .unwrap();
        let dirty_alias: i64 = conn
            .query_row("SELECT COUNT(*) FROM scan_aliases WHERE rel_path='dirty/link.jpg'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(clean_state, "verified");
        assert_eq!(dirty_state, "missing");
        assert_eq!(clean_alias, 1);
        assert_eq!(dirty_alias, 0);
    }

    #[test]
    fn exfat_root_key_upgrade_and_different_volume_isolation() {
        assert!(root_key_matches("volume:ABC-123:999", "volume:ABC-123:999"));
        assert!(root_key_matches("volume:ABC-123:999", "volpath:ABC-123:Photos"));
        assert!(root_key_matches("volume:abc-123:7", "volpath:ABC-123:Photos"));
        assert!(!root_key_matches("volume:ABC-123:999", "volpath:OTHER-456:Photos"));
        assert!(!root_key_matches("volume:ABC-123:7", "volume:ABC-123:999"));
        assert!(!root_key_matches("16777237:7", "16777238:99"));
        assert!(is_volatile_fstype("exfat"));
        assert!(is_volatile_fstype("ExFAT"));
        assert!(is_volatile_fstype("msdos"));
        assert!(is_volatile_fstype("ntfs"));
        assert!(!is_volatile_fstype("apfs"));
        assert!(!is_volatile_fstype("hfs"));
    }

    #[test]
    fn volatile_inode_uses_layer2_size_and_mtime_without_rehash() {
        let known = crate::scan_index::Known {
            id: "file-1".into(),
            missing: false,
            vaulted: false,
            size: 4096,
            modified: 1_700_000_000_000_000_000,
            identity: Some("16777237:42".into()),
        };
        // Persistent FS (APFS) rejects changed inode
        assert!(!known.unchanged_for_fs(4096, 1_700_000_000_000_000_000, "16777238:9999", false));
        // Volatile FS (ExFAT) keeps Layer 2 match when size + mtime_ns match
        assert!(known.unchanged_for_fs(4096, 1_700_000_000_000_000_000, "16777238:9999", true));
        // Volatile FS still detects real content change (size or mtime changed)
        assert!(!known.unchanged_for_fs(4097, 1_700_000_000_000_000_000, "16777238:9999", true));
        assert!(!known.unchanged_for_fs(4096, 1_700_000_000_000_000_001, "16777238:9999", true));
    }

    #[test]
    fn directory_matches_ignores_inode_when_volatile_inode_is_true() {
        let tmp = tempfile::tempdir().unwrap();
        let sub = tmp.path().join("albums");
        fs::create_dir(&sub).unwrap();
        let meta = fs::symlink_metadata(&sub).unwrap();
        let dir = Directory {
            rel: "albums".into(),
            key: "999999:12345".into(),
            mtime: mtime_ns(&meta),
        };
        assert!(!dir.matches(tmp.path(), false));
        assert!(dir.matches(tmp.path(), true));
        let zero_mtime = Directory {
            rel: "albums".into(),
            key: "999999:12345".into(),
            mtime: 0,
        };
        assert!(!zero_mtime.matches(tmp.path(), true));
    }
}
