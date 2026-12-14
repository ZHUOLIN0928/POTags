use anyhow::Result;
use rusqlite::Connection;
use serde_json::{json, Value};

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
