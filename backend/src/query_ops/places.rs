use super::{ensure_library_conn, INSTANT_SQL, LIBRARY_SCOPE};
use crate::engine::Engine;
use anyhow::{anyhow, Result};
use rusqlite::params;
use serde_json::{json, Value};

impl Engine {
    pub fn places_points(&self, p: Value) -> Result<Value> {
        let library_id = p
            .get("library_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| anyhow!("INVALID_PARAMS"))?
            .to_string();
        let limit = p
            .get("limit")
            .and_then(Value::as_i64)
            .unwrap_or(50_000)
            .clamp(1, 200_000);

        self.with_read_conn(|conn| {
            let snapshot = conn.unchecked_transaction()?;
            let conn = &snapshot;
            ensure_library_conn(conn, &library_id)?;

            let all_online: bool = conn
                .query_row(
                    "SELECT NOT EXISTS(SELECT 1 FROM watch_roots WHERE is_online = 0)",
                    [],
                    |r| r.get(0),
                )
                .unwrap_or(false);
            let online_expr = if all_online {
                "EXISTS (SELECT 1 FROM file_instances fi WHERE fi.asset_id = a.asset_id)"
            } else {
                "EXISTS (SELECT 1 FROM file_instances fi JOIN watch_roots wr \
                 ON wr.root_id = fi.watch_root_id WHERE fi.asset_id = a.asset_id AND wr.is_online = 1)"
            };

            let sql = format!(
                "SELECT a.asset_id, a.primary_filename, a.media_kind, a.captured_at, a.imported_at,
                        a.location_label, a.gps_lat, a.gps_lon, a.thumb_rel_path, {online_expr}
                 FROM logical_assets a
                 WHERE a.gps_lat IS NOT NULL AND a.gps_lon IS NOT NULL
                   AND a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE}
                 ORDER BY {INSTANT_SQL} DESC, a.asset_id DESC
                 LIMIT ?2"
            );
            let mut stmt = conn.prepare(&sql)?;
            let items = stmt
                .query_map(params![library_id, limit], |r| {
                    Ok(json!({
                        "asset_id": r.get::<_, String>(0)?,
                        "primary_filename": r.get::<_, String>(1)?,
                        "media_kind": r.get::<_, String>(2)?,
                        "captured_at": r.get::<_, Option<String>>(3)?,
                        "imported_at": r.get::<_, String>(4)?,
                        "location_label": r.get::<_, Option<String>>(5)?,
                        "gps_latitude": r.get::<_, f64>(6)?,
                        "gps_longitude": r.get::<_, f64>(7)?,
                        "thumb_rel_path": r.get::<_, Option<String>>(8)?.filter(|s| !s.is_empty()),
                        "is_online": r.get::<_, i64>(9)? != 0
                    }))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?;

            let total_count: i64 = if (items.len() as i64) < limit {
                items.len() as i64
            } else {
                conn.query_row(
                    &format!(
                        "SELECT COUNT(*) FROM logical_assets a
                         WHERE a.gps_lat IS NOT NULL AND a.gps_lon IS NOT NULL
                           AND a.is_deleted = 0 AND a.vault_state = 'none' AND {LIBRARY_SCOPE}"
                    ),
                    [&library_id],
                    |r| r.get(0),
                )?
            };
            drop(stmt);
            snapshot.commit()?;
            Ok(json!({ "items": items, "total_count": total_count }))
        })
    }
}
