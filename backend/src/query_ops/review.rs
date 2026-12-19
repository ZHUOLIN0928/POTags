use anyhow::Result;
use rusqlite::Connection;
use serde_json::{json, Value};

pub(crate) fn attach_primary_abs_paths(conn: &Connection, items: &mut [Value]) -> Result<()> {
    if items.is_empty() {
        return Ok(());
    }
    let ids: Vec<_> = items.iter().map(|asset| &asset["asset_id"]).collect();
    let encoded = serde_json::to_string(&ids)?;
    let mut stmt = conn.prepare_cached(
        "SELECT page.key, r.abs_path, f.rel_path
         FROM json_each(?1) page
         JOIN file_instances f ON f.asset_id = page.value
         JOIN watch_roots r ON r.root_id = f.watch_root_id
         WHERE r.is_online = 1
         ORDER BY page.key ASC, CASE WHEN f.role = 'primary' THEN 0 ELSE 1 END ASC, f.file_id ASC",
    )?;
    let mut rows = stmt.query([encoded])?;
    while let Some(row) = rows.next()? {
        let index = row.get::<_, usize>(0)?;
        if items[index].get("primary_abs_path").is_some() {
            continue;
        }
        let root: String = row.get(1)?;
        let rel: String = row.get(2)?;
        let root_trim = root.trim_end_matches('/');
        let rel_trim = rel.trim_start_matches('/');
        let abs = if root_trim.is_empty() {
            format!("/{rel_trim}")
        } else if rel_trim.is_empty() {
            root_trim.to_string()
        } else {
            format!("{root_trim}/{rel_trim}")
        };
        if let Some(obj) = items[index].as_object_mut() {
            obj.insert("primary_abs_path".into(), Value::String(abs));
        }
    }
    Ok(())
}

// Bind only the IDs of this page. Keep json_each as the outer loop: at most
// one indexed signal lookup per displayed asset, in one statement, no RPC fan-out.
pub(super) fn hydrate(conn: &Connection, items: &mut [Value]) -> Result<()> {
    let ids: Vec<_> = items.iter().map(|asset| &asset["asset_id"]).collect();
    let encoded = serde_json::to_string(&ids)?;
    let mut stmt = conn.prepare_cached(
        "SELECT page.key, d.extractor_version, d.payload_json
         FROM json_each(?1) page CROSS JOIN asset_signals d
         WHERE d.asset_id = page.value AND d.signal_type = 'phash'
           AND d.extractor_name = 'potags_dedup'",
    )?;
    let mut rows = stmt.query([encoded])?;
    while let Some(row) = rows.next()? {
        let index = row.get::<_, usize>(0)?;
        let raw: String = row.get(2)?;
        if let Ok(Value::Object(mut payload)) = serde_json::from_str(&raw) {
            payload.retain(|key, _| matches!(key.as_str(),
                "is_duplicate" | "group_id" | "duplicate_kind" | "match_basis"
                | "similarity" | "group_size" | "recommended_keep" | "keep_reason"));
            items[index]["signals"] = json!([{
                "signal_type": "phash", "extractor_name": "potags_dedup",
                "extractor_version": row.get::<_, String>(1)?,
                "payload_json": payload
            }]);
        }
    }
    limit_review_to_visible_groups(items);
    Ok(())
}

// Do not expose the size or comparison results of a group whose remaining
// assets may be vaulted, deleted, offline-filtered, or on another page.
// This pass touches the returned page only; no per-member lookups.
fn limit_review_to_visible_groups(items: &mut [Value]) {
    let mut counts = std::collections::HashMap::new();
    for item in items.iter() {
        let payload = &item["signals"][0]["payload_json"];
        if let Some(group) = payload["group_id"].as_str() {
            let library = item["origin_library_id"].as_str().unwrap_or_default();
            *counts.entry((library.to_owned(), group.to_owned())).or_insert(0u64) += 1;
        }
    }
    for item in items {
        let library = item["origin_library_id"].as_str().unwrap_or_default().to_owned();
        let Some(payload) = item.pointer_mut("/signals/0/payload_json").and_then(Value::as_object_mut) else {
            continue;
        };
        let group = payload.get("group_id").and_then(Value::as_str).unwrap_or_default();
        let size = counts.get(&(library, group.to_owned())).copied();
        if size.is_none() || payload.get("group_size").and_then(Value::as_u64) != size {
            payload.retain(|key, _| matches!(key.as_str(), "is_duplicate" | "group_id"));
        }
    }
}
