//! Read-only, bounded album checks. Never promote hashes or change root state.
mod probe;

use crate::{library_tools::asset_id_for_path, query_ops::LIBRARY_SCOPE, Engine};
use anyhow::{ensure, Result};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::{
    collections::{BTreeSet, HashMap, HashSet},
    path::PathBuf,
};

#[derive(Deserialize)]
pub(crate) struct AuditParams {
    library_id: String,
    items: Vec<Target>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Target {
    asset_id: Option<String>,
    primary_path: Option<String>,
    #[serde(default)]
    live_photo: bool,
}

#[derive(PartialEq)]
struct IndexedFile {
    root: PathBuf,
    location: String,
    relative: PathBuf,
    online: bool,
    role: String,
    size: u64,
    mtime: i64,
    state: String,
    hash: String,
    verified_at: String,
}

#[derive(PartialEq)]
struct Asset {
    id: String,
    live: bool,
    files: Vec<IndexedFile>,
}

#[derive(Serialize, PartialEq, Eq, Clone, Copy, Debug)]
#[serde(rename_all = "snake_case")]
enum CopyState {
    Indexed,
    Missing,
    Offline,
    Unverified,
    UnknownDevice,
}

#[derive(Serialize)]
struct CopyDetail {
    location: String,
    filename: String,
    role: String,
    state: CopyState,
}

#[derive(Debug, Eq, PartialEq, Ord, PartialOrd, Serialize)]
#[serde(rename_all = "snake_case")]
enum Issue {
    SingleDisk,
    MissingPrimary,
    MissingLiveVideo,
    MissingRaw,
    Offline,
    Unverified,
    UnknownDevice,
    HashConflict,
    SplitSet,
}

#[derive(Serialize, Default)]
struct Finding {
    issues: BTreeSet<Issue>,
    copies: Vec<CopyDetail>,
}

impl Finding {
    fn unknown() -> Self {
        Self {
            issues: BTreeSet::from([Issue::Unverified]),
            copies: Vec::new(),
        }
    }
}

impl Engine {
    pub(crate) fn backup_audit(&self, params: AuditParams) -> Result<Value> {
        let mut probe = probe::Probe::default();
        self.audit_with(params, |f| probe.inspect(f))
    }

    fn audit_with(
        &self,
        params: AuditParams,
        mut inspect: impl FnMut(&IndexedFile) -> Result<u64, CopyState>,
    ) -> Result<Value> {
        ensure!((1..=128).contains(&params.items.len()), "INVALID_PARAMS");
        let snapshot = || {
            let db = self.db_lock();
            ensure!(db.conn.query_row(
                "SELECT EXISTS(SELECT 1 FROM libraries WHERE library_id = ?1 AND merge_state = 'active')",
                [&params.library_id], |r| r.get::<_, bool>(0))?, "LIBRARY_NOT_FOUND");
            params
                .items
                .iter()
                .map(|item| read_asset(&db.conn, &params.library_id, item))
                .collect::<Result<Vec<_>>>()
        };
        let before = snapshot()?;
        // Disk I/O (including disconnected volumes) must not hold the SQLite mutex.
        let findings = before
            .iter()
            .map(|a| match a {
                Some(asset) => classify(asset, &mut inspect),
                None => Finding::unknown(),
            })
            .collect::<Vec<_>>();
        // If an asset moved to the Vault, was deleted, remapped or changed during
        // the probe, don't return old filenames or stale positive evidence.
        let current = snapshot()?;
        let items = findings
            .into_iter()
            .enumerate()
            .map(|(i, finding)| {
                if before[i] == current[i] {
                    finding
                } else {
                    Finding::unknown()
                }
            })
            .collect::<Vec<_>>();
        Ok(serde_json::json!({ "items": items }))
    }
}

fn read_asset(conn: &Connection, library: &str, target: &Target) -> Result<Option<Asset>> {
    let id = match (&target.asset_id, &target.primary_path) {
        (Some(id), None) if !id.is_empty() => crate::query_ops::resolve_alias(conn, id)?,
        (None, Some(path)) => match asset_id_for_path(conn, library, path) {
            Ok(id) => id,
            Err(e) if e.to_string() == "ASSET_NOT_FOUND" => return Ok(None),
            Err(e) => return Err(e),
        },
        _ => anyhow::bail!("INVALID_PARAMS"),
    };
    let live = conn
        .prepare_cached(&format!(
            "SELECT media_kind = 'live_photo' FROM logical_assets a
         WHERE a.asset_id = ?2 AND a.vault_state = 'none' AND a.is_deleted = 0 AND {LIBRARY_SCOPE}"
        ))?
        .query_row(params![library, id], |r| r.get::<_, bool>(0))
        .optional()?;
    let Some(live) = live else { return Ok(None) };
    // Only the active library and its visible attachments can supply copies.
    // XMP sidecars do not replace a primary, RAW or Live Photo component.
    let mut stmt = conn.prepare_cached(
        "SELECT r.abs_path, r.display_name, f.rel_path, r.is_online,
                f.role, f.byte_size, f.mtime_ns, f.hash_state,
                coalesce(f.blake3_hash,''), coalesce(f.last_verified_at,'')
         FROM file_instances f JOIN watch_roots r ON r.root_id = f.watch_root_id
         JOIN libraries l ON l.library_id = r.library_id
         WHERE f.asset_id = ?2 AND f.role <> 'xmp_sidecar'
           AND (l.library_id = ?1 OR (l.merge_state = 'merged_attached' AND
                EXISTS (SELECT 1 FROM libraries WHERE library_id = ?1 AND is_primary = 1)))
         ORDER BY f.file_id",
    )?;
    let files = stmt
        .query_map(params![library, id], |r| {
            Ok(IndexedFile {
                root: r.get::<_, String>(0)?.into(),
                location: r.get(1)?,
                relative: r.get::<_, String>(2)?.into(),
                online: r.get(3)?,
                role: r.get(4)?,
                size: r.get(5)?,
                mtime: r.get(6)?,
                state: r.get(7)?,
                hash: r.get::<_, String>(8)?.to_ascii_lowercase(),
                verified_at: r.get(9)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(Some(Asset {
        id,
        live: live || target.live_photo,
        files,
    }))
}

fn classify(
    asset: &Asset,
    inspect: &mut impl FnMut(&IndexedFile) -> Result<u64, CopyState>,
) -> Finding {
    let mut result = Finding::default();
    let mut disks: HashMap<&str, HashSet<u64>> = HashMap::new();
    let mut hashes = HashMap::new();
    disks.insert("primary", HashSet::new());
    if asset.live {
        disks.insert("live_video", HashSet::new());
    }
    for f in &asset.files {
        let role = f.role.as_str();
        let set = disks.entry(role).or_default();
        let state = match inspect(f) {
            Ok(disk) => {
                if hashes
                    .insert(role, &f.hash)
                    .is_some_and(|old| old != &f.hash)
                    || (role == "primary"
                        && asset
                            .id
                            .strip_prefix("b3:")
                            .is_some_and(|hash| hash != f.hash))
                {
                    result.issues.insert(Issue::HashConflict);
                }
                set.insert(disk);
                CopyState::Indexed
            }
            Err(state) => {
                result.issues.insert(match state {
                    CopyState::Missing => missing_issue(role),
                    CopyState::Offline => Issue::Offline,
                    CopyState::UnknownDevice => Issue::UnknownDevice,
                    _ => Issue::Unverified,
                });
                state
            }
        };
        let filename = f
            .relative
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned();
        result.copies.push(CopyDetail {
            filename,
            role: f.role.clone(),
            location: f.location.clone(),
            state,
        });
    }
    // No indexed companion is a gap. An indexed but disconnected one is
    // unknown, not evidence that a user lost their MOV.
    for &role in disks.keys() {
        if !hashes.contains_key(role) && !asset.files.iter().any(|f| f.role == role) {
            result.issues.insert(missing_issue(role));
        }
    }
    let primary = &disks["primary"];
    let complete = primary
        .iter()
        .filter(|disk| disks.values().all(|set| set.contains(*disk)))
        .count();
    if complete == 1 || primary.len() == 1 {
        result.issues.insert(Issue::SingleDisk);
    }
    // Two complete copies must not conceal a third disk that has the
    // still but not its motion component (or vice versa). If a component
    // is offline or unverified, prefer the more specific warning above.
    if disks.values().all(|set| !set.is_empty())
        && disks.values().any(|set| set.len() != complete)
        && result
            .copies
            .iter()
            .all(|copy| copy.state == CopyState::Indexed)
    {
        result.issues.insert(Issue::SplitSet);
    }
    if result.issues.is_empty() {
        result.copies.clear();
    }
    result
}

fn missing_issue(role: &str) -> Issue {
    match role {
        "live_video" => Issue::MissingLiveVideo,
        "raw" => Issue::MissingRaw,
        _ => Issue::MissingPrimary,
    }
}

#[cfg(test)]
mod tests;
