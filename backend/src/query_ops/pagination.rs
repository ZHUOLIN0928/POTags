//! Exact page planning inside the caller-owned catalog snapshot.
use super::{push_param, ASSET_FROM, LIBRARY_SCOPE, VISIBLE_ASSET};
use anyhow::Result;
use rusqlite::{types::Value as SqlValue, Connection};

// A multi-valued IN before the time key in idx_clock_instant / idx_assets_lib_vault_imp
// forces SQLite to sort the whole scope. Equality scans can instead merge in index order.
pub(super) fn indexed_catalog_page(
    conn: &Connection,
    sort_key: &str,
    values: &mut Vec<SqlValue>,
    total: i64,
    offset: i64,
    limit: i64,
) -> Result<Option<String>> {
    // Apply the same membership predicate as COUNT, once per unique library (not per asset).
    // Bound the compound statement; unusually large scopes retain the original query.
    const MAX_STREAMS: usize = 16;
    let mut stmt = conn.prepare(&format!(
        "WITH a(origin_library_id) AS (SELECT library_id FROM libraries)
         SELECT origin_library_id FROM a
         WHERE {LIBRARY_SCOPE} AND origin_library_id <> ?1 LIMIT {MAX_STREAMS}"
    ))?;
    let attached = stmt
        .query_map([&values[0]], |r| r.get::<_, SqlValue>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    if attached.len() >= MAX_STREAMS {
        return Ok(None);
    }
    values.extend(attached);
    let streams = (1..=values.len())
        .map(|i| format!(
            "SELECT a.asset_id AS asset_id, {sort_key} AS stamp {ASSET_FROM}
             WHERE {VISIBLE_ASSET} AND a.origin_library_id = ?{i}"
        ))
        .collect::<Vec<_>>()
        .join(" UNION ALL ");

    // Walk from the nearer end. Reverse BOTH keys (including NULL order), then
    // restore descending order during hydration. Clamp the last partial page first.
    let take = limit.min(total - offset);
    let tail = total - offset - take;
    let (dir, skip) = if tail < offset { ("ASC", tail) } else { ("DESC", offset) };
    let take = push_param(values, SqlValue::Integer(take));
    let skip = push_param(values, SqlValue::Integer(skip));
    Ok(Some(format!(
        "{streams} ORDER BY stamp {dir}, asset_id {dir} LIMIT {take} OFFSET {skip}"
    )))
}

// Only when the *assets*, not just the library registry, all belong to this library.
// Two range seeks also reject orphan IDs. MCP's filtered TEMP view must stay on the
// ordinary scoped query (no rowid assumption). Run entirely inside the page snapshot.
pub(super) fn single_library_count(conn: &Connection, library: &SqlValue) -> Result<Option<i64>> {
    let single: bool = conn.prepare_cached(
        "SELECT NOT EXISTS(SELECT 1 FROM sqlite_temp_master WHERE name='logical_assets')
            AND NOT EXISTS(SELECT 1 FROM logical_assets WHERE origin_library_id < ?1)
            AND NOT EXISTS(SELECT 1 FROM logical_assets WHERE origin_library_id > ?1)"
    )?.query_row([library], |r| r.get(0))?;
    if !single {
        return Ok(None);
    }

    // Avoid counting the much larger hidden range in mostly trashed/vaulted catalogs.
    // This bounded sample selects a plan only: both answers are exact even with rowid gaps.
    let mostly_visible: bool = conn.prepare_cached(&format!(
        "WITH RECURSIVE probe(i) AS (VALUES (0) UNION ALL SELECT i+1 FROM probe WHERE i < 15),
         bounds AS (SELECT (SELECT min(rowid) FROM logical_assets) AS lo,
                           (SELECT max(rowid) FROM logical_assets) AS hi)
         SELECT coalesce(avg((SELECT avg({VISIBLE_ASSET}) FROM
             (SELECT is_deleted, vault_state FROM logical_assets
              WHERE rowid >= lo + (hi-lo)/16*i LIMIT 16) a)) >= 0.6, 0)
         FROM probe, bounds"
    ))?.query_row([], |r| r.get(0))?;
    if !mostly_visible {
        return Ok(None);
    }

    // A bare COUNT(*) lets SQLite count B-tree pages. Subtract disjoint index
    // ranges, not a row-by-row NOT predicate. Both visibility keys are NOT NULL.
    let total = conn.prepare_cached(
        "SELECT (SELECT count(*) FROM logical_assets)
          - (SELECT count(*) FROM logical_assets WHERE origin_library_id=?1 AND is_deleted < 0)
          - (SELECT count(*) FROM logical_assets WHERE origin_library_id=?1 AND is_deleted > 0)
          - (SELECT count(*) FROM logical_assets WHERE origin_library_id=?1 AND is_deleted=0 AND vault_state < 'none')
          - (SELECT count(*) FROM logical_assets WHERE origin_library_id=?1 AND is_deleted=0 AND vault_state > 'none')"
    )?.query_row([library], |r| r.get(0))?;
    Ok(Some(total))
}
