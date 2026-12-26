use crate::{
    personal_search::{
        compute_adaptive_threshold, decode_vec, encode_vec, mean_normalize,
        suggest_untagged_matches, PROTOTYPE_MODEL,
    },
    scheduler::upsert_signal,
    semantic_tags::rebuild_asset_tags_fts,
};
use anyhow::{anyhow, Result};
use rusqlite::{params, Connection, OptionalExtension, Transaction};
use serde_json::{json, Value};
use std::collections::HashSet;

pub use crate::personal_search::{
    encode_vec as encode_prototype_vec, score_personal_concepts,
    search_personal_concepts_with_rejections, search_personal_feedback,
    PROTOTYPE_MODEL as PERSONAL_PROTOTYPE_MODEL,
};

/// 处理前端经 `assets.upsert_signal(extractor_name="user_tags")` 发来的手动标注/纠错/备注请求，
/// 同步更新个人语义原型并返回相似推荐列表。
pub fn apply_user_tag_action(
    tx: &Transaction<'_>,
    asset_id: &str,
    payload: &Value,
    now: &str,
) -> Result<Value> {
    let action = payload.get("action").and_then(Value::as_str).unwrap_or("add").trim();
    let tags: Vec<String> = payload
        .get("tags")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty() && s != "__note__")
                .collect()
        })
        .unwrap_or_default();
    let note = payload.get("note").and_then(Value::as_str).map(str::trim);
    let embed_exif = payload.get("embed_exif").and_then(Value::as_bool).unwrap_or(false);
    let mut note_to_embed: Option<&str> = None;
    let library_id: String = tx.query_row(
        "SELECT origin_library_id FROM logical_assets WHERE asset_id = ?1",
        [asset_id],
        |r| r.get(0),
    )?;

    let mut touched_tags: Vec<String> = Vec::new();
    match action {
        "add" => {
            if tags.is_empty() && note.is_none() {
                return Err(anyhow!("INVALID_PARAMS"));
            }
            for tag in &tags {
                tx.execute(
                    "INSERT OR REPLACE INTO analysis_user_tags(asset_id, tag, polarity, source, note, updated_at)
                     VALUES(?1, ?2, 1, 'user_manual', '', ?3)",
                    params![asset_id, tag, now],
                )?;
                touched_tags.push(tag.clone());
            }
            if let Some(note_text) = note {
                upsert_note(tx, asset_id, note_text, now)?;
                note_to_embed = Some(note_text);
            }
        }
        "remove" => {
            if tags.is_empty() {
                return Err(anyhow!("INVALID_PARAMS"));
            }
            for tag in &tags {
                tx.execute(
                    "DELETE FROM analysis_user_tags WHERE asset_id = ?1 AND tag = ?2",
                    params![asset_id, tag],
                )?;
                touched_tags.push(tag.clone());
            }
        }
        "reject" => {
            if tags.is_empty() {
                return Err(anyhow!("INVALID_PARAMS"));
            }
            for tag in &tags {
                tx.execute(
                    "INSERT OR REPLACE INTO analysis_user_tags(asset_id, tag, polarity, source, note, updated_at)
                     VALUES(?1, ?2, -1, 'user_reject', '', ?3)",
                    params![asset_id, tag, now],
                )?;
                touched_tags.push(tag.clone());
            }
            strip_rejected_from_auto_tags_signal(tx, asset_id, &tags, now)?;
        }
        "set_note" => {
            let note_text = note.ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
            upsert_note(tx, asset_id, note_text, now)?;
            note_to_embed = Some(note_text);
        }
        _ => return Err(anyhow!("INVALID_PARAMS")),
    }

    let mut prototypes = Vec::new();
    for tag in &touched_tags {
        prototypes.push(recompute_personal_prototype(tx, &library_id, tag, now)?);
    }
    sync_user_tags_signal(tx, asset_id, now)?;
    rebuild_asset_tags_fts(tx, asset_id)?;
    let note_embedded = if embed_exif {
        if let Some(note_text) = note_to_embed {
            match crate::payload_hash::sync_note_to_primary_photo(tx, asset_id, note_text, now) {
                Ok(ok) => ok,
                Err(err) => {
                    eprintln!("POTags note embed skipped for {asset_id}: {err}");
                    false
                }
            }
        } else {
            false
        }
    } else {
        false
    };

    Ok(json!({ "action": action, "asset_id": asset_id, "prototypes": prototypes, "note_embedded": note_embedded }))
}

fn upsert_note(tx: &Transaction<'_>, asset_id: &str, note_text: &str, now: &str) -> Result<()> {
    if note_text.is_empty() {
        tx.execute("DELETE FROM analysis_user_tags WHERE asset_id = ?1 AND tag = '__note__'", [asset_id])?;
    } else {
        tx.execute(
            "INSERT OR REPLACE INTO analysis_user_tags(asset_id, tag, polarity, source, note, updated_at)
             VALUES(?1, '__note__', 1, 'user_note', ?2, ?3)",
            params![asset_id, note_text, now],
        )?;
    }
    Ok(())
}

pub(crate) fn sync_user_tags_signal(tx: &Transaction<'_>, asset_id: &str, now: &str) -> Result<()> {
    let (mut pos_tags, mut rejected_tags, mut note) = (Vec::new(), Vec::new(), String::new());
    let mut stmt = tx.prepare(
        "SELECT tag, polarity, note FROM analysis_user_tags WHERE asset_id = ?1 ORDER BY updated_at ASC, tag ASC",
    )?;
    let mut rows = stmt.query([asset_id])?;
    while let Some(row) = rows.next()? {
        let (tag, pol, n): (String, i64, String) = (row.get(0)?, row.get(1)?, row.get(2)?);
        if tag == "__note__" {
            note = n;
        } else if pol > 0 {
            pos_tags.push(tag);
        } else if pol < 0 {
            rejected_tags.push(tag);
        }
    }
    let mut summary_parts = pos_tags.clone();
    if !note.is_empty() {
        summary_parts.push(note.clone());
    }
    let payload = json!({ "tags": pos_tags, "rejected_tags": rejected_tags, "note": note });
    upsert_signal(
        tx, &format!("signal-{asset_id}-user-tags"), asset_id, "exif_extended",
        "user_tags", "1", Some(1.0), Some(&summary_parts.join(" ")), &payload.to_string(), now,
    )
}

fn strip_rejected_from_auto_tags_signal(
    tx: &Transaction<'_>,
    asset_id: &str,
    rejected: &[String],
    now: &str,
) -> Result<()> {
    let sig_id = format!("signal-{asset_id}-auto-tags");
    let Some(raw_json) = tx
        .query_row("SELECT payload_json FROM asset_signals WHERE signal_id = ?1", [&sig_id], |r| r.get::<_, String>(0))
        .optional()?
    else {
        return Ok(());
    };
    let Ok(mut doc) = serde_json::from_str::<Value>(&raw_json) else {
        return Ok(());
    };
    let rej_set: HashSet<&str> = rejected.iter().map(String::as_str).collect();
    if let Some(arr) = doc.get_mut("tags").and_then(Value::as_array_mut) {
        arr.retain(|item| item.get("tag").and_then(Value::as_str).map(|t| !rej_set.contains(t)).unwrap_or(true));
        let summary = arr.iter().filter_map(|item| item.get("tag").and_then(Value::as_str)).collect::<Vec<_>>().join(" ");
        tx.execute(
            "UPDATE asset_signals SET text_summary = ?1, payload_json = ?2, updated_at = ?3 WHERE signal_id = ?4",
            params![summary, doc.to_string(), now, sig_id],
        )?;
    }
    Ok(())
}

/// 用该概念下所有正/负样本的冻结 SigLIP2 向量重算个人原型中心与自适应阈值，并返回相似推荐。
pub fn recompute_personal_prototype(
    tx: &Transaction<'_>,
    library_id: &str,
    tag: &str,
    now: &str,
) -> Result<Value> {
    let mut stmt = tx.prepare(
        "SELECT ut.asset_id, ut.polarity, sv.vector_blob
         FROM analysis_user_tags ut
         JOIN logical_assets a ON a.asset_id = ut.asset_id
         LEFT JOIN analysis_semantic_vectors sv ON sv.asset_id = ut.asset_id AND sv.model_name = ?2
         WHERE ut.tag = ?1 AND a.is_deleted = 0 AND a.vault_state = 'none'
           AND (a.origin_library_id = ?3 OR EXISTS (
                SELECT 1 FROM libraries l
                WHERE l.library_id = a.origin_library_id AND l.merge_state = 'merged_attached'
                  AND EXISTS (SELECT 1 FROM libraries p WHERE p.library_id = ?3 AND p.is_primary = 1)
           ))",
    )?;
    let (mut pos_vecs, mut neg_vecs, mut tagged_ids) = (Vec::new(), Vec::new(), HashSet::new());
    let (mut pos_total, mut neg_total) = (0i64, 0i64);
    let mut rows = stmt.query(params![tag, PROTOTYPE_MODEL, library_id])?;
    while let Some(row) = rows.next()? {
        let (aid, pol, blob): (String, i64, Option<Vec<u8>>) = (row.get(0)?, row.get(1)?, row.get(2)?);
        tagged_ids.insert(aid);
        if pol > 0 {
            pos_total += 1;
            if let Some(v) = blob.map(|b| decode_vec(&b)).filter(|v| !v.is_empty()) {
                pos_vecs.push(v);
            }
        } else if pol < 0 {
            neg_total += 1;
            if let Some(v) = blob.map(|b| decode_vec(&b)).filter(|v| !v.is_empty()) {
                neg_vecs.push(v);
            }
        }
    }
    if pos_total == 0 && neg_total == 0 {
        tx.execute(
            "DELETE FROM analysis_personal_concepts WHERE library_id = ?1 AND tag = ?2 AND model_name = ?3",
            params![library_id, tag, PROTOTYPE_MODEL],
        )?;
        return Ok(json!({ "tag": tag, "pos_count": 0, "neg_count": 0, "ready": false, "suggested_matches": [] }));
    }
    let pos_centroid = mean_normalize(&pos_vecs);
    let neg_centroid = mean_normalize(&neg_vecs);
    let threshold = compute_adaptive_threshold(&pos_vecs, pos_centroid.as_deref());
    tx.execute(
        "INSERT OR REPLACE INTO analysis_personal_concepts(
            library_id, tag, model_name, pos_count, neg_count,
            pos_centroid_blob, neg_centroid_blob, threshold, updated_at
         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
        params![
            library_id, tag, PROTOTYPE_MODEL, pos_total, neg_total,
            pos_centroid.as_deref().map(encode_vec), neg_centroid.as_deref().map(encode_vec),
            threshold as f64, now
        ],
    )?;
    let suggested = match pos_centroid {
        Some(ref pc) => suggest_untagged_matches(tx, library_id, pc, neg_centroid.as_deref(), threshold, &tagged_ids, 5)?,
        None => Vec::new(),
    };
    Ok(json!({
        "tag": tag, "pos_count": pos_total, "neg_count": neg_total,
        "ready": pos_centroid.is_some(),
        "threshold": (threshold * 1000.0).round() / 1000.0,
        "suggested_matches": suggested,
    }))
}

pub fn load_rejected_tags(conn: &Connection, asset_id: &str) -> Result<HashSet<String>> {
    let mut stmt = conn.prepare("SELECT tag FROM analysis_user_tags WHERE asset_id = ?1 AND polarity < 0")?;
    let set = stmt.query_map([asset_id], |r| r.get::<_, String>(0))?.collect::<rusqlite::Result<HashSet<_>>>()?;
    Ok(set)
}
