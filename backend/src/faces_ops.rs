use crate::engine::uuid;
use crate::face_model::{
    build_identity_model, decode_embedding_fallback, decode_vec_blob, dot_normalized,
    encode_sub_protos, encode_vec_blob, PositiveSample,
};
use anyhow::{anyhow, Result};
use rusqlite::{params, OptionalExtension, Transaction};
use serde_json::Value;

/// 统一人物纠错与标注入口（整簇命名、按 ID 重命名、单张/批量拆簇负反馈、单张重归属与稳定 ID 合并）。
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
        "rename_identity" => {
            let identity_id = payload
                .get("identity_id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
            let display_name = payload
                .get("display_name")
                .or_else(|| payload.get("name"))
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
            rename_identity_by_id(tx, identity_id, display_name, now).map(|_| ())
        }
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

/// 按稳定 `identity_id` 重命名整个人物（自动同名合并 + 同步 FTS5 人物名索引）。
pub fn rename_identity_by_id(
    tx: &Transaction<'_>,
    identity_id: &str,
    display_name: &str,
    now: &str,
) -> Result<String> {
    let library_id: String = tx
        .query_row(
            "SELECT library_id FROM analysis_face_identities WHERE identity_id = ?1",
            [identity_id],
            |r| r.get(0),
        )
        .optional()?
        .ok_or_else(|| anyhow!("FACE_NOT_FOUND"))?;
    let target_identity: Option<String> = tx
        .query_row(
            "SELECT identity_id FROM analysis_face_identities WHERE library_id = ?1 AND display_name = ?2",
            params![library_id, display_name],
            |row| row.get(0),
        )
        .optional()?;
    let final_id = if let Some(target) = target_identity.filter(|t| t != identity_id) {
        merge_cluster_into(tx, identity_id, &target, now)?;
        target
    } else {
        identity_id.to_string()
    };
    tx.execute(
        "UPDATE analysis_face_identities SET display_name = ?1, user_labeled = 1, updated_at = ?2 WHERE identity_id = ?3",
        params![display_name, now, final_id],
    )?;
    sync_identity_assets_fts(tx, &final_id)?;
    Ok(final_id)
}

fn label_whole_cluster(tx: &Transaction<'_>, asset_id: &str, payload: &Value, now: &str) -> Result<()> {
    let ordinal = payload["face_ordinal"].as_i64().ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let display_name = payload["display_name"]
        .as_str()
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let (_, source_identity) = load_observation_owner(tx, asset_id, ordinal)?;
    rename_identity_by_id(tx, &source_identity, display_name, now)?;
    Ok(())
}

fn unassign_single_face(tx: &Transaction<'_>, asset_id: &str, payload: &Value, now: &str) -> Result<()> {
    let ordinal = payload["face_ordinal"].as_i64().ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let (library_id, old_identity, emb_json, emb_blob) = load_observation_full(tx, asset_id, ordinal)?;
    let new_identity = format!("person-auto-{}", uuid());
    tx.execute(
        "INSERT INTO analysis_face_identities(
            identity_id, library_id, display_name, embedding_json, embedding_blob, sample_count, user_labeled, created_at, updated_at
         ) VALUES(?1, ?2, NULL, ?3, ?4, 1, 0, ?5, ?5)",
        params![new_identity, library_id, emb_json, emb_blob, now],
    )?;
    tx.execute(
        "UPDATE analysis_face_observations SET identity_id = ?1, is_user_confirmed = 0
         WHERE asset_id = ?2 AND face_ordinal = ?3",
        params![new_identity, asset_id, ordinal],
    )?;
    tx.execute(
        "INSERT OR REPLACE INTO analysis_face_rejections(
            asset_id, face_ordinal, rejected_identity_id, embedding_blob, created_at
         ) VALUES(?1, ?2, ?3, ?4, ?5)",
        params![asset_id, ordinal, old_identity, emb_blob, now],
    )?;
    recompute_identity_prototype(tx, &old_identity, now)?;
    let _ = crate::semantic_tags::rebuild_asset_tags_fts(tx, asset_id);
    Ok(())
}

/// 批量从某个人物中移除多张错误人脸：记录负原型、更新该人物权重模型，并把彼此高度相似的被移除脸聚合为一个/少数新人物而非 N 个孤立单张簇。
pub fn batch_unassign_faces(
    tx: &Transaction<'_>,
    library_id: &str,
    person_id: &str,
    items: &[(String, i64)],
    now: &str,
) -> Result<(Vec<String>, Vec<String>)> {
    let (_, created, suspects) =
        batch_unassign_faces_detailed(tx, library_id, person_id, items, now)?;
    Ok((created, suspects))
}

pub fn batch_unassign_faces_detailed(
    tx: &Transaction<'_>,
    library_id: &str,
    person_id: &str,
    items: &[(String, i64)],
    now: &str,
) -> Result<(usize, Vec<String>, Vec<String>)> {
    let mut removed: Vec<(String, i64, String, Vec<u8>, Vec<f32>)> = Vec::new();
    let mut seen_obs = std::collections::HashSet::new();
    for (asset_id, ordinal) in items {
        if !seen_obs.insert((asset_id.clone(), *ordinal)) {
            continue;
        }
        let Ok((lib, old_id, emb_json, emb_blob)) = load_observation_full(tx, asset_id, *ordinal) else {
            continue;
        };
        if lib != library_id || old_id != person_id {
            continue;
        }
        let Some(vec) = decode_embedding_fallback(Some(&emb_blob), &emb_json) else {
            continue;
        };
        tx.execute(
            "INSERT OR REPLACE INTO analysis_face_rejections(
                asset_id, face_ordinal, rejected_identity_id, embedding_blob, created_at
             ) VALUES(?1, ?2, ?3, ?4, ?5)",
            params![asset_id, ordinal, person_id, emb_blob, now],
        )?;
        removed.push((asset_id.clone(), *ordinal, emb_json, emb_blob, vec));
    }

    // 把被移出的错误人脸内部按更新质心聚合（同图互斥），避免拆出 N 个碎簇或首帧偏移
    let mut created_clusters: Vec<(String, Vec<f32>, Vec<f32>, Vec<String>)> = Vec::new();
    for (asset_id, ordinal, emb_json, emb_blob, vec) in &removed {
        let matched_idx = created_clusters
            .iter()
            .enumerate()
            .filter(|(_, (_, _, _, assets))| !assets.contains(asset_id))
            .filter_map(|(idx, (_, _, proto, _))| {
                dot_normalized(vec, proto).filter(|&s| s >= 0.48).map(|s| (idx, s))
            })
            .max_by(|a, b| a.1.total_cmp(&b.1))
            .map(|(idx, _)| idx);

        let target_id = if let Some(idx) = matched_idx {
            for (acc, &v) in created_clusters[idx].1.iter_mut().zip(vec.iter()) {
                *acc += v;
            }
            created_clusters[idx].2 = created_clusters[idx].1.clone();
            crate::face_model::normalize_in_place(&mut created_clusters[idx].2);
            created_clusters[idx].3.push(asset_id.clone());
            created_clusters[idx].0.clone()
        } else {
            let new_id = format!("person-auto-{}", uuid());
            tx.execute(
                "INSERT INTO analysis_face_identities(
                    identity_id, library_id, display_name, embedding_json, embedding_blob, sample_count, user_labeled, created_at, updated_at
                 ) VALUES(?1, ?2, NULL, ?3, ?4, 1, 0, ?5, ?5)",
                params![new_id, library_id, emb_json, emb_blob, now],
            )?;
            created_clusters.push((new_id.clone(), vec.clone(), vec.clone(), vec![asset_id.clone()]));
            new_id
        };

        tx.execute(
            "UPDATE analysis_face_observations SET identity_id = ?1, is_user_confirmed = 0
             WHERE asset_id = ?2 AND face_ordinal = ?3",
            params![target_id, asset_id, ordinal],
        )?;
        let _ = crate::semantic_tags::rebuild_asset_tags_fts(tx, asset_id);
    }

    for (cid, _, _, _) in &created_clusters {
        recompute_identity_prototype(tx, cid, now)?;
    }
    recompute_identity_prototype(tx, person_id, now)?;

    // 扫描旧人物中是否还有与刚移出错脸高度相似的疑似残留错误资产，供 UI 提示复查
    let mut suspects = Vec::new();
    if !removed.is_empty() {
        let mut stmt = tx.prepare(
            "SELECT asset_id, embedding_blob, embedding_json FROM analysis_face_observations WHERE identity_id = ?1",
        )?;
        let rows = stmt.query_map([person_id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, Option<Vec<u8>>>(1)?,
                r.get::<_, String>(2)?,
            ))
        })?;
        for row in rows {
            let (aid, blob, j) = row?;
            if let Some(v) = decode_embedding_fallback(blob.as_deref(), &j) {
                if removed
                    .iter()
                    .any(|(_, _, _, _, neg)| dot_normalized(&v, neg).unwrap_or(0.0) >= 0.54)
                {
                    if !suspects.contains(&aid) {
                        suspects.push(aid);
                    }
                }
            }
        }
    }

    let new_ids = created_clusters.into_iter().map(|(id, _, _, _)| id).collect();
    Ok((removed.len(), new_ids, suspects))
}

fn reassign_single_face(tx: &Transaction<'_>, asset_id: &str, payload: &Value, now: &str) -> Result<()> {
    let ordinal = payload["face_ordinal"].as_i64().ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let (library_id, old_identity, emb_json, emb_blob) = load_observation_full(tx, asset_id, ordinal)?;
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
                "INSERT INTO analysis_face_identities(
                    identity_id, library_id, display_name, embedding_json, embedding_blob, sample_count, user_labeled, created_at, updated_at
                 ) VALUES(?1, ?2, ?3, ?4, ?5, 1, 1, ?6, ?6)",
                params![new_id, library_id, name, emb_json, emb_blob, now],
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
        "UPDATE analysis_face_observations SET identity_id = ?1, is_user_confirmed = 1
         WHERE asset_id = ?2 AND face_ordinal = ?3",
        params![target_id, asset_id, ordinal],
    )?;
    // 重归属同样为旧人物写入负样本排斥，并清除目标人物上的历史误拒记录
    tx.execute(
        "INSERT OR REPLACE INTO analysis_face_rejections(
            asset_id, face_ordinal, rejected_identity_id, embedding_blob, created_at
         ) VALUES(?1, ?2, ?3, ?4, ?5)",
        params![asset_id, ordinal, old_identity, emb_blob, now],
    )?;
    tx.execute(
        "DELETE FROM analysis_face_rejections
         WHERE asset_id = ?1 AND face_ordinal = ?2 AND rejected_identity_id = ?3",
        params![asset_id, ordinal, target_id],
    )?;
    recompute_identity_prototype(tx, &old_identity, now)?;
    recompute_identity_prototype(tx, &target_id, now)?;
    let _ = crate::semantic_tags::rebuild_asset_tags_fts(tx, asset_id);
    Ok(())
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

fn load_observation_full(tx: &Transaction<'_>, asset_id: &str, ordinal: i64) -> Result<(String, String, String, Vec<u8>)> {
    let (lib, id, json_str, blob_opt): (String, String, String, Option<Vec<u8>>) = tx
        .query_row(
            "SELECT library_id, identity_id, embedding_json, embedding_blob
             FROM analysis_face_observations WHERE asset_id = ?1 AND face_ordinal = ?2",
            params![asset_id, ordinal],
            |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?, row.get(3)?)),
        )
        .optional()?
        .ok_or_else(|| anyhow!("FACE_NOT_FOUND"))?;
    let blob = match blob_opt {
        Some(b) if !b.is_empty() => b,
        _ => decode_embedding_fallback(None, &json_str)
            .map(|v| encode_vec_blob(&v))
            .unwrap_or_default(),
    };
    Ok((lib, id, json_str, blob))
}

pub(crate) fn merge_cluster_into(tx: &Transaction<'_>, source: &str, target: &str, now: &str) -> Result<()> {
    tx.execute(
        "UPDATE analysis_face_observations SET identity_id = ?1 WHERE identity_id = ?2",
        params![target, source],
    )?;
    // 迁移收藏/封面偏好（保留 target 既有非空封面，继承任一方收藏状态）
    if let Some((s_fav, s_cover)) = tx
        .query_row(
            "SELECT is_favorite, cover_asset_id FROM analysis_face_prefs WHERE identity_id = ?1",
            [source],
            |r| Ok((r.get::<_, i64>(0)?, r.get::<_, Option<String>>(1)?)),
        )
        .optional()?
    {
        tx.execute(
            "INSERT INTO analysis_face_prefs(identity_id, is_favorite, is_hidden, cover_asset_id, updated_at)
             VALUES(?1, ?2, 0, ?3, ?4)
             ON CONFLICT(identity_id) DO UPDATE SET
               is_favorite = MAX(analysis_face_prefs.is_favorite, excluded.is_favorite),
               cover_asset_id = COALESCE(analysis_face_prefs.cover_asset_id, excluded.cover_asset_id),
               updated_at = excluded.updated_at",
            params![target, s_fav, s_cover, now],
        )?;
        tx.execute("DELETE FROM analysis_face_prefs WHERE identity_id = ?1", [source])?;
    }
    // 迁移 source 的负样本记录到 target，并清理因合并产生的自冲突拒识记录
    tx.execute(
        "INSERT OR IGNORE INTO analysis_face_rejections(asset_id, face_ordinal, rejected_identity_id, embedding_blob, created_at)
         SELECT asset_id, face_ordinal, ?1, embedding_blob, created_at
         FROM analysis_face_rejections WHERE rejected_identity_id = ?2",
        params![target, source],
    )?;
    tx.execute("DELETE FROM analysis_face_rejections WHERE rejected_identity_id = ?1", [source])?;
    tx.execute(
        "DELETE FROM analysis_face_rejections
         WHERE rejected_identity_id = ?1
           AND EXISTS (
               SELECT 1 FROM analysis_face_observations o
               WHERE o.asset_id = analysis_face_rejections.asset_id
                 AND o.face_ordinal = analysis_face_rejections.face_ordinal
                 AND o.identity_id = ?1
           )",
        [target],
    )?;
    recompute_identity_prototype(tx, target, now)?;
    tx.execute("DELETE FROM analysis_face_identities WHERE identity_id = ?1", [source])?;
    sync_identity_assets_fts(tx, target)?;
    Ok(())
}

fn sync_identity_assets_fts(tx: &Transaction<'_>, identity_id: &str) -> Result<()> {
    let assets: Vec<String> = {
        let mut stmt = tx.prepare("SELECT DISTINCT asset_id FROM analysis_face_observations WHERE identity_id = ?1")?;
        let rows = stmt
            .query_map([identity_id], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };
    for aid in assets {
        let _ = crate::semantic_tags::rebuild_asset_tags_fts(tx, &aid);
    }
    Ok(())
}

/// 基于质量加权 + Rocchio 负样本推离 + 多子原型 + 自适应阈值，重算单个人物的完整权重模型。
pub(crate) fn recompute_identity_prototype(tx: &Transaction<'_>, identity_id: &str, now: &str) -> Result<()> {
    let positives: Vec<PositiveSample> = {
        let mut stmt = tx.prepare(
            "SELECT embedding_blob, embedding_json, COALESCE(quality_score, 1.0), COALESCE(is_user_confirmed, 0)
             FROM analysis_face_observations WHERE identity_id = ?1",
        )?;
        let rows = stmt.query_map([identity_id], |row| {
            Ok((
                row.get::<_, Option<Vec<u8>>>(0)?,
                row.get::<_, String>(1)?,
                row.get::<_, f32>(2)?,
                row.get::<_, i64>(3)?,
            ))
        })?;
        let mut out = Vec::new();
        for r in rows {
            let (blob, json_s, quality, confirmed) = r?;
            if let Some(embedding) = decode_embedding_fallback(blob.as_deref(), &json_s) {
                out.push(PositiveSample {
                    embedding,
                    quality,
                    user_confirmed: confirmed != 0,
                });
            }
        }
        out
    };
    if positives.is_empty() {
        tx.execute("DELETE FROM analysis_face_prefs WHERE identity_id = ?1", [identity_id])?;
        tx.execute("DELETE FROM analysis_face_rejections WHERE rejected_identity_id = ?1", [identity_id])?;
        tx.execute("DELETE FROM analysis_face_identities WHERE identity_id = ?1", [identity_id])?;
        return Ok(());
    }

    let negatives: Vec<Vec<f32>> = {
        let mut stmt = tx.prepare(
            "SELECT r.embedding_blob, o.embedding_blob, o.embedding_json
             FROM analysis_face_rejections r
             LEFT JOIN analysis_face_observations o
               ON o.asset_id = r.asset_id AND o.face_ordinal = r.face_ordinal
             WHERE r.rejected_identity_id = ?1",
        )?;
        let rows = stmt.query_map([identity_id], |row| {
            Ok((
                row.get::<_, Option<Vec<u8>>>(0)?,
                row.get::<_, Option<Vec<u8>>>(1)?,
                row.get::<_, Option<String>>(2)?,
            ))
        })?;
        let mut out = Vec::new();
        for r in rows {
            let (rb, ob, oj) = r?;
            if let Some(v) = rb
                .as_deref()
                .and_then(decode_vec_blob)
                .or_else(|| ob.as_deref().and_then(decode_vec_blob))
                .or_else(|| oj.as_deref().and_then(|s| serde_json::from_str::<Vec<f32>>(s).ok()))
            {
                out.push(v);
            }
        }
        out
    };

    let base = crate::faces::face_cluster_threshold();
    let Some(built) = build_identity_model(&positives, &negatives, base) else {
        return Ok(());
    };
    let main_blob = encode_vec_blob(&built.main_proto);
    let sub_blob = encode_sub_protos(&built.sub_protos);
    tx.execute(
        "UPDATE analysis_face_identities
         SET embedding_json = ?1, embedding_blob = ?2, sub_prototypes_blob = ?3,
             adaptive_threshold = ?4, negative_count = ?5, sample_count = ?6, updated_at = ?7
         WHERE identity_id = ?8",
        params![
            serde_json::to_string(&built.main_proto)?,
            main_blob,
            sub_blob,
            built.adaptive_threshold,
            built.negative_count,
            positives.len() as i64,
            now,
            identity_id
        ],
    )?;
    Ok(())
}
