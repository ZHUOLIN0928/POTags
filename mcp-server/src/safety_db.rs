use crate::redact::{is_privacy_guard_blocked, SafetyFilterMode};
use anyhow::{Context, Result};
use rusqlite::{Connection, OpenFlags, OptionalExtension};
use serde_json::Value;
use std::{collections::HashSet, path::Path};

fn open_readonly_conn(db_path: &Path) -> Result<Connection> {
    let conn = Connection::open_with_flags(db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)
        .with_context(|| format!("failed to open read-only sqlite at '{}'", db_path.display()))?;
    conn.execute_batch(
        "PRAGMA query_only = ON;
         PRAGMA busy_timeout = 5000;",
    )?;
    Ok(conn)
}

fn resolve_alias(conn: &Connection, asset_id: &str) -> Result<String> {
    let canonical: Option<String> = conn
        .query_row(
            "SELECT canonical_asset_id FROM asset_id_aliases WHERE old_asset_id = ?1",
            [asset_id],
            |row| row.get(0),
        )
        .optional()?;
    Ok(canonical.unwrap_or_else(|| asset_id.to_string()))
}

/// Checks whether a single asset is visible (`is_deleted = 0`, `vault_state = 'none'`)
/// and passes `safety_filter_mode` in read-only SQLite.
pub fn is_asset_allowed(db_path: &Path, asset_id: &str, mode: SafetyFilterMode) -> Result<bool> {
    let conn = open_readonly_conn(db_path)?;
    let canonical = resolve_alias(&conn, asset_id)?;
    let visible: Option<(i64, String)> = conn
        .query_row(
            "SELECT is_deleted, vault_state FROM logical_assets WHERE asset_id = ?1",
            [&canonical],
            |row| Ok((row.get(0)?, row.get(1)?)),
        )
        .optional()?;
    let Some((is_deleted, vault_state)) = visible else {
        return Ok(false);
    };
    if is_deleted != 0 || vault_state != "none" {
        return Ok(false);
    }
    if mode == SafetyFilterMode::Off {
        return Ok(true);
    }
    let mut stmt = conn.prepare(
        "SELECT payload_json FROM asset_signals
         WHERE asset_id = ?1 AND extractor_name = 'potags_privacy_guard'",
    )?;
    let mut rows = stmt.query([&canonical])?;
    while let Some(row) = rows.next()? {
        let raw: String = row.get(0)?;
        if let Ok(payload) = serde_json::from_str::<Value>(&raw) {
            if is_privacy_guard_blocked(&payload, mode) {
                return Ok(false);
            }
        }
    }
    Ok(true)
}

/// Batch-verifies `vault_state = 'none'`, `is_deleted = 0`, and `safety_filter_mode`
/// for a list of candidate `asset_id`s in a single read-only SQL snapshot.
pub fn filter_allowed_asset_ids(
    db_path: &Path,
    asset_ids: &[String],
    mode: SafetyFilterMode,
) -> Result<HashSet<String>> {
    if asset_ids.is_empty() {
        return Ok(HashSet::new());
    }
    let conn = open_readonly_conn(db_path)?;
    let ids_json = serde_json::to_string(asset_ids)?;

    let mut allowed = HashSet::new();
    {
        let mut stmt = conn.prepare(
            "SELECT a.asset_id
             FROM json_each(?1) req
             JOIN logical_assets a ON a.asset_id = req.value
             WHERE a.is_deleted = 0 AND a.vault_state = 'none'",
        )?;
        let mut rows = stmt.query([&ids_json])?;
        while let Some(row) = rows.next()? {
            allowed.insert(row.get::<_, String>(0)?);
        }
    }

    if mode == SafetyFilterMode::Off || allowed.is_empty() {
        return Ok(allowed);
    }

    let mut blocked = HashSet::new();
    let mut stmt = conn.prepare(
        "SELECT s.asset_id, s.payload_json
         FROM json_each(?1) req
         JOIN asset_signals s ON s.asset_id = req.value
         WHERE s.extractor_name = 'potags_privacy_guard'",
    )?;
    let mut rows = stmt.query([&ids_json])?;
    while let Some(row) = rows.next()? {
        let id: String = row.get(0)?;
        let raw: String = row.get(1)?;
        if let Ok(payload) = serde_json::from_str::<Value>(&raw) {
            if is_privacy_guard_blocked(&payload, mode) {
                blocked.insert(id);
            }
        }
    }
    for id in blocked {
        allowed.remove(&id);
    }
    Ok(allowed)
}

/// Applies the same vault-hiding rules as `Engine::open_for_mcp`'s `TEMP VIEW albums`
/// onto `albums.list` responses proxied from `potagsd`.
pub fn filter_albums_by_db(db_path: &Path, mut albums: Value) -> Result<Value> {
    let conn = open_readonly_conn(db_path)?;
    let mut stmt = conn.prepare(
        "SELECT a.album_id
         FROM albums a
         WHERE NOT EXISTS (
             SELECT 1 FROM logical_assets v
             WHERE v.asset_id = a.cover_asset_id AND v.vault_state != 'none'
         ) AND (
             NOT EXISTS (SELECT 1 FROM album_assets WHERE album_id = a.album_id)
             OR EXISTS (
                 SELECT 1 FROM album_assets m
                 JOIN logical_assets p USING(asset_id)
                 WHERE m.album_id = a.album_id
                   AND p.vault_state = 'none' AND p.is_deleted = 0
             )
         )",
    )?;
    let visible: HashSet<String> = stmt
        .query_map([], |row| row.get::<_, String>(0))?
        .collect::<rusqlite::Result<HashSet<_>>>()?;

    if let Some(user_albums) = albums.get_mut("user_albums").and_then(Value::as_array_mut) {
        user_albums.retain(|album| {
            album
                .get("album_id")
                .and_then(Value::as_str)
                .is_some_and(|id| visible.contains(id))
        });
    }
    Ok(albums)
}
