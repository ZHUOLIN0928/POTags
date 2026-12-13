use crate::engine::uuid;
use anyhow::{anyhow, Result};
use rusqlite::{params, OptionalExtension, Transaction};
use serde_json::Value;

/// 统一人物纠错与标注入口（整簇命名 + 单张拆簇 `unassign` + 单张重归属 `scope: "single"` + 按稳定 ID 合并 `merge_identities`）。
pub fn set_face_identity_label(
    tx: &Transaction<'_>,
    asset_id: &str,
    payload: &Value,
    now: &str,
) -> Result<()> {
    let action = payload.get("action").and_then(Value::as_str).unwrap_or("label");
    match action {
        "unassign" => unassign_single_face(tx, asset_id, payload, now),
        "merge_identities" => merge_identities_by_id(tx, payload, now),
        "label" | "reassign" => {
            if payload.get("scope").and_then(Value::as_str) == Some("single") || action == "reassign"
            {
                reassign_single_face(tx, asset_id, payload, now)
            } else {
                label_whole_cluster(tx, asset_id, payload, now)
            }
        }
        _ => Err(anyhow!("INVALID_PARAMS")),
    }
}

fn label_whole_cluster(tx: &Transaction<'_>, asset_id: &str, payload: &Value, now: &str) -> Result<()> {
    let ordinal = payload["face_ordinal"].as_i64().ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let display_name = payload["display_name"]
        .as_str()
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let (library_id, source_identity) = load_observation_owner(tx, asset_id, ordinal)?;
    let target_identity: Option<String> = tx
        .query_row(
            "SELECT identity_id FROM analysis_face_identities WHERE library_id = ?1 AND display_name = ?2",
            params![library_id, display_name],
            |row| row.get(0),
        )
        .optional()?;
    let final_id = if let Some(target) = target_identity.filter(|t| t != &source_identity) {
        merge_cluster_into(tx, &source_identity, &target, now)?;
        target
    } else {
        source_identity
    };
    tx.execute(
        "UPDATE analysis_face_identities SET display_name = ?1, user_labeled = 1, updated_at = ?2 WHERE identity_id = ?3",
        params![display_name, now, final_id],
    )?;
    Ok(())
}

fn unassign_single_face(tx: &Transaction<'_>, asset_id: &str, payload: &Value, now: &str) -> Result<()> {
    let ordinal = payload["face_ordinal"].as_i64().ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let (library_id, old_identity, emb) = load_observation_full(tx, asset_id, ordinal)?;
    let new_identity = format!("person-auto-{}", uuid());
    tx.execute(
        "INSERT INTO analysis_face_identities(identity_id, library_id, display_name, embedding_json, sample_count, user_labeled, created_at, updated_at)
         VALUES(?1, ?2, NULL, ?3, 1, 0, ?4, ?4)",
        params![new_identity, library_id, emb, now],
    )?;
    tx.execute(
        "UPDATE analysis_face_observations SET identity_id = ?1 WHERE asset_id = ?2 AND face_ordinal = ?3",
        params![new_identity, asset_id, ordinal],
    )?;
    tx.execute(
        "INSERT OR REPLACE INTO analysis_face_rejections(asset_id, face_ordinal, rejected_identity_id, created_at)
         VALUES(?1, ?2, ?3, ?4)",
        params![asset_id, ordinal, old_identity, now],
    )?;
    recompute_identity_prototype(tx, &old_identity, now)
}

fn reassign_single_face(tx: &Transaction<'_>, asset_id: &str, payload: &Value, now: &str) -> Result<()> {
    let ordinal = payload["face_ordinal"].as_i64().ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let (library_id, old_identity, emb) = load_observation_full(tx, asset_id, ordinal)?;
    let target_id = if let Some(tid) = payload.get("target_identity_id").and_then(Value::as_str) {
        let ok = tx
            .query_row(
                "SELECT 1 FROM analysis_face_identities WHERE identity_id = ?1 AND library_id = ?2",
                params![tid, library_id],
                |_| Ok(()),
            )
            .optional()?
            .is_some();
        if !ok {
            return Err(anyhow!("FACE_NOT_FOUND"));
        }
        tid.to_string()
    } else if let Some(name) = payload
        .get("display_name")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|n| !n.is_empty())
    {
        if let Some(existing) = tx
            .query_row(
                "SELECT identity_id FROM analysis_face_identities WHERE library_id = ?1 AND display_name = ?2",
                params![library_id, name],
                |r| r.get::<_, String>(0),
            )
            .optional()?
        {
            existing
        } else {
            let new_id = format!("person-{}", uuid());
            tx.execute(
                "INSERT INTO analysis_face_identities(identity_id, library_id, display_name, embedding_json, sample_count, user_labeled, created_at, updated_at)
                 VALUES(?1, ?2, ?3, ?4, 1, 1, ?5, ?5)",
                params![new_id, library_id, name, emb, now],
            )?;
            new_id
        }
    } else {
        return Err(anyhow!("INVALID_PARAMS"));
    };
    if target_id == old_identity {
        return Ok(());
    }
    tx.execute(
        "UPDATE analysis_face_observations SET identity_id = ?1 WHERE asset_id = ?2 AND face_ordinal = ?3",
        params![target_id, asset_id, ordinal],
    )?;
    recompute_identity_prototype(tx, &old_identity, now)?;
    recompute_identity_prototype(tx, &target_id, now)
}

fn merge_identities_by_id(tx: &Transaction<'_>, payload: &Value, now: &str) -> Result<()> {
    let source = payload
        .get("source_identity_id")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let target = payload
        .get("target_identity_id")
        .and_then(Value::as_str)
        .filter(|s| !s.trim().is_empty())
        .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    if source == target {
        return Ok(());
    }
    let s_lib: String = tx
        .query_row("SELECT library_id FROM analysis_face_identities WHERE identity_id = ?1", [source], |r| r.get(0))
        .optional()?
        .ok_or_else(|| anyhow!("FACE_NOT_FOUND"))?;
    let t_lib: String = tx
        .query_row("SELECT library_id FROM analysis_face_identities WHERE identity_id = ?1", [target], |r| r.get(0))
        .optional()?
        .ok_or_else(|| anyhow!("FACE_NOT_FOUND"))?;
    if s_lib != t_lib {
        return Err(anyhow!("MERGE_CONFLICT"));
    }
    merge_cluster_into(tx, source, target, now)
}

fn load_observation_owner(tx: &Transaction<'_>, asset_id: &str, ordinal: i64) -> Result<(String, String)> {
    tx.query_row(
        "SELECT library_id, identity_id FROM analysis_face_observations WHERE asset_id = ?1 AND face_ordinal = ?2",
        params![asset_id, ordinal],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )
    .optional()?
    .ok_or_else(|| anyhow!("FACE_NOT_FOUND"))
}

fn load_observation_full(tx: &Transaction<'_>, asset_id: &str, ordinal: i64) -> Result<(String, String, String)> {
    tx.query_row(
        "SELECT library_id, identity_id, embedding_json FROM analysis_face_observations WHERE asset_id = ?1 AND face_ordinal = ?2",
        params![asset_id, ordinal],
        |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)),
    )
    .optional()?
    .ok_or_else(|| anyhow!("FACE_NOT_FOUND"))
}

fn merge_cluster_into(tx: &Transaction<'_>, source: &str, target: &str, now: &str) -> Result<()> {
    tx.execute(
        "UPDATE analysis_face_observations SET identity_id = ?1 WHERE identity_id = ?2",
        params![target, source],
    )?;
    recompute_identity_prototype(tx, target, now)?;
    tx.execute("DELETE FROM analysis_face_identities WHERE identity_id = ?1", [source])?;
    Ok(())
}

pub(crate) fn recompute_identity_prototype(tx: &Transaction<'_>, identity_id: &str, now: &str) -> Result<()> {
    let embeddings = {
        let mut stmt = tx.prepare("SELECT embedding_json FROM analysis_face_observations WHERE identity_id = ?1")?;
        let rows = stmt
            .query_map([identity_id], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };
    if embeddings.is_empty() {
        tx.execute("DELETE FROM analysis_face_identities WHERE identity_id = ?1", [identity_id])?;
        return Ok(());
    }
    let first: Vec<f32> = serde_json::from_str(&embeddings[0])?;
    let mut prototype = vec![0.0f32; first.len()];
    for encoded in &embeddings {
        let vector: Vec<f32> = serde_json::from_str(encoded)?;
        for (sum, value) in prototype.iter_mut().zip(vector) {
            *sum += value;
        }
    }
    crate::faces::normalize_prototype(&mut prototype);
    tx.execute(
        "UPDATE analysis_face_identities SET embedding_json = ?1, sample_count = ?2, updated_at = ?3 WHERE identity_id = ?4",
        params![serde_json::to_string(&prototype)?, embeddings.len() as i64, now, identity_id],
    )?;
    Ok(())
}
