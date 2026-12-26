//! One owner per active physical file, not per hash or path. All ownership
//! operations run in the same SQLite transaction as their file_instances row.
use crate::payload_hash::PayloadHash;
use anyhow::Result;
use rusqlite::{params, OptionalExtension, Transaction};
use std::{collections::HashMap, path::PathBuf};

pub(crate) struct Known {
    pub id: String,
    pub missing: bool,
    pub vaulted: bool,
    pub size: i64,
    pub modified: i64,
    pub identity: Option<String>,
}

impl Known {
    /// 三层映射：持久 inode 文件系统校验 Layer 1 `(dev, ino)`；
    /// ExFAT 等易变 inode 文件系统回退至 Layer 2 `(rel_path, size, mtime_ns)`，避免重挂后全量重置 BLAKE3。
    pub fn unchanged_for_fs(&self, size: i64, time: i64, key: &str, volatile_inode: bool) -> bool {
        self.vaulted
            || (!self.missing
                && self.size == size
                && self.modified == time
                && (volatile_inode || self.identity.as_deref().is_none_or(|k| k == key)))
    }
}

pub(crate) fn existing(db: &rusqlite::Connection, rid: &str) -> Result<HashMap<String, Known>> {
    let mut stmt = db.prepare_cached(
        "SELECT f.rel_path, f.file_id, f.hash_state='missing', a.vault_state!='none',
                f.byte_size, f.mtime_ns, s.identity
         FROM file_instances f JOIN logical_assets a ON a.asset_id=f.asset_id
         LEFT JOIN scan_files s ON s.file_id=f.file_id WHERE f.watch_root_id=?1",
    )?;
    let rows = stmt
        .query_map([rid], |r| {
            Ok((
                r.get(0)?,
                Known {
                    id: r.get(1)?,
                    missing: r.get(2)?,
                    vaulted: r.get(3)?,
                    size: r.get(4)?,
                    modified: r.get(5)?,
                    identity: r.get(6)?,
                },
            ))
        })?
        .collect::<rusqlite::Result<_>>()?;
    Ok(rows)
}

/// Look up *before* creating a temp asset, including when a previous pass
/// has already promoted the original to its permanent BLAKE3 id.
pub(crate) fn alias(
    tx: &Transaction<'_>,
    lib: &str,
    key: &str,
    rid: &str,
    rel: &str,
) -> Result<Option<String>> {
    let owner: Option<(String, String, bool)> = tx
        .prepare_cached(
            "SELECT f.file_id, f.asset_id, f.watch_root_id=?3 AND f.rel_path=?4
         FROM scan_files s JOIN file_instances f ON f.file_id=s.file_id
         WHERE s.library_id=?1 AND s.identity=?2",
        )?
        .query_row(params![lib, key, rid, rel], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })
        .optional()?;
    let Some((fid, aid, same)) = owner else {
        return Ok(None);
    };
    if !same {
        tx.prepare_cached("INSERT OR REPLACE INTO scan_aliases(root_id,rel_path,file_id) VALUES(?1,?2,?3)")?
            .execute(params![rid, rel, fid])?;
    }
    Ok(Some(aid))
}

pub(crate) fn claim(tx: &Transaction<'_>, lib: &str, key: &str, fid: &str) -> Result<()> {
    tx.prepare_cached("INSERT INTO scan_files(library_id,identity,file_id) VALUES(?1,?2,?3)")?
        .execute(params![lib, key, fid])?;
    Ok(())
}

/// If a user detaches an overlapping root, keep its records, annotations and
/// offline thumbnails attached to a surviving alias; never move a disk file.
pub(crate) fn transfer_on_detach(tx: &Transaction<'_>, rid: &str) -> Result<()> {
    let mut stmt = tx.prepare_cached(
        "SELECT f.file_id, a.root_id, a.rel_path FROM file_instances f
         JOIN scan_aliases a ON a.file_id=f.file_id JOIN watch_roots w ON w.root_id=a.root_id
         WHERE f.watch_root_id=?1 AND a.root_id!=?1
         ORDER BY w.is_online DESC, a.root_id, a.rel_path",
    )?;
    let aliases = stmt
        .query_map([rid], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, String>(2)?,
            ))
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    for (fid, dest, rel) in aliases {
        let moved = tx.execute(
            "UPDATE OR IGNORE file_instances SET watch_root_id=?1, rel_path=?2 WHERE file_id=?3 AND watch_root_id=?4",
            params![dest,rel,fid,rid]
        )?;
        if moved > 0 {
            tx.execute(
                "DELETE FROM scan_aliases WHERE root_id=?1 AND rel_path=?2",
                params![dest, rel],
            )?;
            tx.execute("DELETE FROM scan_events WHERE root_id=?1", [&dest])?;
        }
    }
    Ok(())
}

pub(crate) fn precompute_payload_hashes(
    files: &[crate::scanner::ScannedFile],
    existing: &HashMap<String, Known>,
) -> HashMap<PathBuf, PayloadHash> {
    let mut out = HashMap::new();
    for f in files {
        if existing.get(&f.rel_path).is_some_and(|old| !old.vaulted) {
            if let Ok(Some(ph)) = crate::payload_hash::payload_blake3_if_invariant(&f.path) {
                out.insert(f.path.clone(), ph);
            }
        }
    }
    out
}

pub(crate) fn reconcile_changed(
    tx: &Transaction<'_>,
    known: &HashMap<String, Known>,
    changed: &[crate::scanner::ScannedFile],
    precomputed: Option<&HashMap<PathBuf, PayloadHash>>,
) -> Result<(usize, usize)> {
    let (mut recovered, mut modified) = (0, 0);
    for f in changed {
        let Some(old) = known.get(&f.rel_path) else {
            continue;
        };
        if old.vaulted {
            continue;
        }
        if old.missing {
            recovered += 1;
        }
        let matched = match precomputed {
            Some(map) => match map.get(&f.path) {
                Some(ph) => crate::payload_hash::matches_precomputed_payload_hash(tx, &old.id, ph)?,
                None => false,
            },
            None => crate::payload_hash::matches_existing_payload_hash(tx, &old.id, &f.path)?,
        };
        if matched {
            let now = crate::db::Database::now();
            tx.prepare_cached(
                "UPDATE file_instances SET byte_size=?1, mtime_ns=?2, quick_hash=?3,
                 hash_state='verified', last_verified_at=?4 WHERE file_id=?5",
            )?
            .execute(params![f.byte_size, f.mtime_ns, f.quick_hash, now, old.id])?;
            continue;
        }
        modified += tx
            .prepare_cached(
                "UPDATE file_instances SET byte_size=?1, mtime_ns=?2, quick_hash=?3,
             blake3_hash=NULL, last_verified_at=NULL, hash_state='pending' WHERE file_id=?4",
            )?
            .execute(params![f.byte_size, f.mtime_ns, f.quick_hash, old.id])?;
    }
    Ok((recovered, modified))
}

#[allow(dead_code)]
pub(crate) fn reconcile(
    tx: &Transaction<'_>,
    lib: &str,
    rid: &str,
    known: &HashMap<String, Known>,
    seen: &HashMap<String, String>,
    changed: &[crate::scanner::ScannedFile],
) -> Result<(usize, usize, usize)> {
    reconcile_with_hashes(tx, lib, rid, known, seen, changed, None)
}

pub(crate) fn reconcile_with_hashes(
    tx: &Transaction<'_>,
    lib: &str,
    rid: &str,
    known: &HashMap<String, Known>,
    seen: &HashMap<String, String>,
    changed: &[crate::scanner::ScannedFile],
    precomputed: Option<&HashMap<PathBuf, PayloadHash>>,
) -> Result<(usize, usize, usize)> {
    let mut missing = 0;
    // Rebuild this root's secondary links when a real traversal runs.
    tx.execute("DELETE FROM scan_aliases WHERE root_id=?1", [rid])?;
    for (rel, old) in known {
        if old.vaulted {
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
    // Existing v1 libraries have no physical keys. Backfill in place without a
    // second media read or recreating logical assets. Keep historical links.
    for (rel, key) in seen {
        if let Some(old) = known.get(rel) {
            if !old.vaulted && old.identity.as_ref() != Some(key) && alias(tx, lib, key, rid, rel)?.is_none()
            {
                claim(tx, lib, key, &old.id)?;
            }
        }
    }
    let (recovered, modified) = reconcile_changed(tx, known, changed, precomputed)?;
    Ok((missing, recovered, modified))
}

pub(crate) struct Mount {
    pub root: String,
    pub job: String,
    pub guard: Option<crate::engine::RootScanGuard>,
}

pub(crate) fn register(
    engine: &crate::engine::Engine,
    p: &crate::models::LibraryMountRootParams,
    path: &str,
    key: &str,
) -> Result<Mount> {
    use crate::{db::Database, engine::uuid, library_ops::path_name};
    let mut db = engine.db_lock();
    anyhow::ensure!(db.library_exists(&p.library_id)?, "LIBRARY_NOT_FOUND");
    // Serialize the read-before-insert across independent daemon connections.
    let tx = db
        .conn
        .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    let existing: Option<(String, Option<String>)> = tx
        .query_row(
            "SELECT r.root_id, s.identity FROM watch_roots r LEFT JOIN scan_roots s USING(root_id)
         WHERE r.library_id=?1 AND (s.identity=?2 OR r.abs_path=?3 OR r.abs_path=?4)
         ORDER BY s.identity=?2 DESC LIMIT 1",
            params![p.library_id, key, path, p.abs_path],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    if let Some((root, stored)) = existing {
        if let Some(ref old_key) = stored {
            anyhow::ensure!(crate::scan_cache::root_key_matches(old_key, key), "ROOT_OFFLINE");
            if old_key != key {
                tx.execute("UPDATE scan_roots SET identity = ?1 WHERE root_id = ?2", params![key, root])?;
                tx.execute("UPDATE watch_roots SET is_online = 1, last_seen_at = ?1 WHERE root_id = ?2", params![Database::now(), root])?;
            }
        }
        let job = tx
            .query_row(
                "SELECT job_id FROM background_jobs WHERE library_id=?1 AND job_type='quick_scan'
             ORDER BY created_at DESC LIMIT 1",
                [&p.library_id],
                |r| r.get(0),
            )
            .optional()?
            .unwrap_or_else(|| format!("job-{}", uuid()));
        return Ok(Mount {
            root,
            job,
            guard: None,
        });
    }
    let root = format!("root-{}", uuid());
    let job = format!("job-{}", uuid());
    let now = Database::now();
    let name = p.display_name.as_deref().unwrap_or_else(|| path_name(path));
    let guard = engine
        .try_begin_root_scan(&root)
        .ok_or_else(|| anyhow::anyhow!("scan busy"))?;
    tx.execute(
        "INSERT INTO watch_roots(root_id,library_id,display_name,abs_path,is_online,auto_ingest_new,last_seen_at,created_at)
         VALUES(?1,?2,?3,?4,1,?5,?6,?6)",
        params![root,p.library_id,name,path,p.auto_ingest_new.unwrap_or(true),now],
    )?;
    tx.execute(
        "INSERT INTO scan_roots(root_id,library_id,identity) VALUES(?1,?2,?3)",
        params![root, p.library_id, key],
    )?;
    tx.execute(
        "INSERT INTO background_jobs(job_id,library_id,job_type,title,status,schedule_policy,
         total_items,processed_items,failed_items,current_item_label,created_at,updated_at)
         VALUES(?1,?2,'quick_scan','快速扫描入库',
             CASE WHEN EXISTS (SELECT 1 FROM analysis_library_policy WHERE library_id=?2 AND policy='paused')
                  THEN 'paused' ELSE 'running' END,
             'idle_only',0,0,0,'快速扫描入库',?3,?3)",
        params![job, p.library_id, now],
    )?;
    // The initial cursor and the scan job must become visible together.
    crate::job_checkpoints::save_scan_checkpoint(
        &tx,
        &p.library_id,
        "scanning",
        &crate::job_checkpoints::ScanCheckpointCursor {
            root_id: root.clone(),
            abs_path: path.to_string(),
            scan_job_id: job.clone(),
            remaining_dirs: vec![path.to_string()],
        },
        0,
        0,
    )?;
    tx.commit()?;
    Ok(Mount {
        root,
        job,
        guard: Some(guard),
    })
}
