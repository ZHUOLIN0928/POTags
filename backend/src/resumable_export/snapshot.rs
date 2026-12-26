use crate::export_ops::resolve_alias_chain;
use anyhow::{anyhow, ensure, Result};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, path::Path};

#[derive(Serialize, Deserialize)]
pub(super) struct Snapshot {
    pub folder: String,
    pub parts: Vec<Part>,
}

#[derive(Serialize, Deserialize)]
pub(super) struct Part {
    pub name: String,
    pub role: String,
    pub size: u64,
    pub quick: String,
    pub mtimes: Vec<i64>,
    pub hash: Option<String>,
}

pub(super) struct Source {
    pub root: String,
    pub relative: String,
    pub mtime: i64,
    pub hash: Option<String>,
}

fn visible(conn: &Connection, library: &str, raw: &str) -> Result<(String, String)> {
    let id = resolve_alias_chain(conn, raw)?;
    let media_kind = conn
        .query_row(
            "SELECT a.media_kind FROM logical_assets a
         JOIN libraries l ON l.library_id=a.origin_library_id
         WHERE a.asset_id=?1 AND a.is_deleted=0 AND a.vault_state='none'
           AND (l.library_id=?2 OR (l.merge_state='merged_attached' AND EXISTS(
                SELECT 1 FROM libraries WHERE library_id=?2 AND is_primary=1)))",
            params![id, library],
            |r| r.get(0),
        )
        .optional()?
        .ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?;
    Ok((id, media_kind))
}

// A component can have several identical copies on different disks. A device
// path is a candidate, never its identity. Missing files still belong to the
// selection, even if only the still image of a Live Photo is currently online.
type Components = BTreeMap<(String, u64, String), Vec<Source>>;

fn components(conn: &Connection, library: &str, raw: &str) -> Result<Components> {
    let (id, kind) = visible(conn, library, raw)?;
    let mut stmt = conn.prepare_cached(
        "SELECT f.role, f.byte_size, f.quick_hash, r.abs_path, f.rel_path, f.mtime_ns, f.blake3_hash
         FROM file_instances f JOIN watch_roots r ON f.watch_root_id=r.root_id
         JOIN libraries l ON l.library_id=r.library_id
         WHERE f.asset_id=?1 AND (l.library_id=?2 OR
           (l.merge_state='merged_attached' AND EXISTS(
              SELECT 1 FROM libraries WHERE library_id=?2 AND is_primary=1)))
         ORDER BY f.rel_path, f.watch_root_id",
    )?;
    let mut rows = stmt.query(params![id, library])?;
    let mut components = Components::new();
    while let Some(row) = rows.next()? {
        let role: String = row.get(0)?;
        let mut hash: Option<String> = row.get(6)?;
        if let ("primary", Some(canonical)) = (role.as_str(), id.strip_prefix("b3:")) {
            ensure!(
                hash.as_deref().is_none_or(|h| h == canonical),
                "原片指纹不一致"
            );
            hash = Some(canonical.to_owned());
        }
        components
            .entry((role, row.get(1)?, row.get(2)?))
            .or_default()
            .push(Source {
                root: row.get(3)?,
                relative: row.get(4)?,
                mtime: row.get(5)?,
                hash,
            });
    }
    let has = |role: &str| components.keys().any(|k| k.0 == role);
    ensure!(
        has("primary") && (kind != "live_photo" || has("live_video")),
        "组合原片索引不完整"
    );
    Ok(components)
}

impl Snapshot {
    pub fn capture(conn: &Connection, library: &str, id: &str) -> Result<Self> {
        let mut parts = Vec::new();
        let mut names = std::collections::HashSet::new();
        for ((role, size, quick), sources) in components(conn, library, id)? {
            let name = Path::new(&sources[0].relative)
                .file_name()
                .and_then(|n| n.to_str())
                .ok_or_else(|| anyhow!("INVALID_PARAMS"))?
                .to_owned();
            ensure!(
                names.insert(name.to_lowercase()),
                "组合原片中有多个不同内容的同名文件"
            );
            let hash = sources.iter().find_map(|s| s.hash.clone());
            ensure!(
                sources
                    .iter()
                    .filter_map(|s| s.hash.as_ref())
                    .all(|h| Some(h) == hash.as_ref()),
                "副本指纹不一致，请检查原片"
            );
            parts.push(Part {
                name,
                role,
                size,
                quick,
                mtimes: sources.iter().map(|s| s.mtime).collect(),
                hash,
            });
        }
        let primary = parts
            .iter()
            .find(|p| p.role == "primary")
            .ok_or_else(|| anyhow!("组合原片索引不完整"))?;
        let stem: String = Path::new(&primary.name)
            .file_stem()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| "asset".to_string())
            .chars()
            .take(40)
            .collect();
        // Stable across temp -> b3 promotion and across repeated export requests.
        let key = blake3::hash(format!("{}:{}", primary.size, primary.quick).as_bytes()).to_hex();
        Ok(Self {
            folder: format!("{}-{}", stem, &key[..16]),
            parts,
        })
    }

    pub fn resolve(&self, conn: &Connection, library: &str, raw: &str) -> Result<Vec<Vec<Source>>> {
        let mut current = components(conn, library, raw)?;
        ensure!(current.len() == self.parts.len(), "原片组合发生变化");
        self.parts
            .iter()
            .map(|p| {
                let sources = current
                    .remove(&(p.role.clone(), p.size, p.quick.clone()))
                    .ok_or_else(|| anyhow!("原片身份发生变化"))?;
                if let Some(expected) = &p.hash {
                    ensure!(
                        sources
                            .iter()
                            .any(|s| s.hash.as_ref().is_none_or(|h| h == expected)),
                        "原片指纹已更新"
                    );
                }
                Ok(sources)
            })
            .collect()
    }
}
