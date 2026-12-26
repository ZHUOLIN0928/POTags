use crate::{
    db::Database,
    engine::Engine,
    face_model::{
        decode_embedding_fallback, dot_normalized, encode_vec_blob, load_single_identity_model,
        HARD_NEG_REJECT_SIM, SOFT_NEG_PENALTY_FLOOR,
    },
    faces_ops::recompute_identity_prototype,
    query_ops::{ensure_library, ensure_library_conn, resolve_alias},
};
use anyhow::{anyhow, Result};
use rusqlite::{params, OptionalExtension};
use serde_json::{json, Value};
use std::path::PathBuf;

/// Apple Photos 同款「确认更多照片」主动自标注闭环：
/// 1. `people.review_candidates`：基于多子原型与负样本排斥模型，筛出灰区候选人脸；
/// 2. `people.review_decision`：无论确认还是否决，均立即重算归一化原型特征与自适应边界权重。
impl Engine {
    pub fn people_review_candidates(&self, p: Value) -> Result<Value> {
        let lib_id = p
            .get("library_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
        let person_id = p
            .get("person_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
        let limit = p.get("limit").and_then(Value::as_u64).unwrap_or(24).clamp(1, 100) as usize;
        let min_sim = p.get("min_similarity").and_then(Value::as_f64).unwrap_or(0.32) as f32;
        let max_sim = p.get("max_similarity").and_then(Value::as_f64).unwrap_or(0.88) as f32;
        if !min_sim.is_finite() || !max_sim.is_finite() || min_sim > max_sim {
            return Err(anyhow!("INVALID_PARAMS"));
        }

        self.with_read_conn(|conn| {
            ensure_library_conn(conn, lib_id)?;

            let target_model = load_single_identity_model(conn, person_id)?
                .ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?;

            let mut stmt = conn.prepare(
                "SELECT o.asset_id, o.face_ordinal, o.identity_id, o.embedding_blob, o.embedding_json,
                        o.bbox_json, a.primary_filename, r.abs_path, f.rel_path,
                        COALESCE(i.sample_count, 1)
                 FROM analysis_face_observations o
                 JOIN analysis_face_identities i ON i.identity_id = o.identity_id
                 JOIN logical_assets a ON a.asset_id = o.asset_id
                 LEFT JOIN file_instances f ON f.asset_id = o.asset_id AND f.role = 'primary'
                 LEFT JOIN watch_roots r ON r.root_id = f.watch_root_id
                 WHERE o.library_id = ?1
                   AND o.identity_id != ?2
                   AND COALESCE(i.user_labeled, 0) = 0
                   AND COALESCE(o.quality_score, 1.0) >= 0.22
                   AND a.is_deleted = 0
                   AND a.vault_state = 'none'
                   AND NOT EXISTS (
                       SELECT 1 FROM analysis_face_rejections rej
                       WHERE rej.asset_id = o.asset_id
                         AND rej.face_ordinal = o.face_ordinal
                         AND rej.rejected_identity_id = ?2
                   )
                   AND NOT EXISTS (
                       SELECT 1 FROM analysis_face_observations own
                       WHERE own.asset_id = o.asset_id AND own.identity_id = ?2
                   )",
            )?;

            struct RawCand {
                asset_id: String,
                face_ordinal: i64,
                current_identity_id: String,
                similarity: f32,
                bbox: Value,
                primary_filename: String,
                abs_path: Option<String>,
            }

            let mut scored: Vec<RawCand> = Vec::new();
            let rows = stmt.query_map(params![lib_id, person_id], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, i64>(1)?,
                    row.get::<_, String>(2)?,
                    row.get::<_, Option<Vec<u8>>>(3)?,
                    row.get::<_, String>(4)?,
                    row.get::<_, String>(5)?,
                    row.get::<_, String>(6)?,
                    row.get::<_, Option<String>>(7)?,
                    row.get::<_, Option<String>>(8)?,
                    row.get::<_, i64>(9)?,
                ))
            })?;

            for row in rows {
                let (
                    asset_id,
                    face_ordinal,
                    cur_id,
                    emb_blob,
                    emb_json,
                    bbox_json,
                    fname,
                    root_abs,
                    rel,
                    cluster_size,
                ) = row?;
                let Some(emb) = decode_embedding_fallback(emb_blob.as_deref(), &emb_json) else {
                    continue;
                };
                let Some(main_sim) = dot_normalized(&target_model.main_proto, &emb) else {
                    continue;
                };
                let sub_max = target_model
                    .sub_protos
                    .iter()
                    .filter_map(|s| dot_normalized(s, &emb))
                    .fold(main_sim, f32::max);
                let mut sim = 0.65 * main_sim + 0.35 * sub_max;
                // 阻止已形成的大簇低分脸频繁被跨簇拉取去确认，除非余弦足够高
                if main_sim < min_sim - 0.05 || (cluster_size >= 5 && sim < 0.56) {
                    continue;
                }

                // 已被移除/拒识的错误人物近邻直接过滤，不反复骚扰用户确认
                let max_neg = target_model
                    .neg_protos
                    .iter()
                    .filter_map(|n| dot_normalized(n, &emb))
                    .fold(f32::NEG_INFINITY, f32::max);
                if max_neg.is_finite() {
                    if max_neg >= sim - 0.03 || (max_neg >= HARD_NEG_REJECT_SIM && sim < max_neg + 0.14) {
                        continue;
                    }
                    if max_neg > SOFT_NEG_PENALTY_FLOOR {
                        sim -= (max_neg - SOFT_NEG_PENALTY_FLOOR) * 0.45;
                    }
                }
                if sim < min_sim || sim > max_sim {
                    continue;
                }
                let abs_path = match (root_abs, rel) {
                    (Some(ra), Some(rl)) => Some(PathBuf::from(ra).join(rl).to_string_lossy().into_owned()),
                    _ => None,
                };
                let bbox = serde_json::from_str::<Value>(&bbox_json).unwrap_or_else(|_| json!({}));
                scored.push(RawCand {
                    asset_id,
                    face_ordinal,
                    current_identity_id: cur_id,
                    similarity: sim,
                    bbox,
                    primary_filename: fname,
                    abs_path,
                });
            }

            scored.sort_by(|a, b| b.similarity.total_cmp(&a.similarity));
            let total = scored.len();
            let items: Vec<Value> = scored
                .into_iter()
                .take(limit)
                .map(|c| {
                    json!({
                        "asset_id": c.asset_id,
                        "face_ordinal": c.face_ordinal,
                        "current_identity_id": c.current_identity_id,
                        "similarity": (c.similarity * 1000.0).round() / 1000.0,
                        "bbox": c.bbox,
                        "primary_filename": c.primary_filename,
                        "abs_path": c.abs_path,
                    })
                })
                .collect();

            Ok(json!({
                "person_id": person_id,
                "total_candidates": total,
                "candidates": items
            }))
        })
    }

    pub fn people_review_decision(&self, p: Value) -> Result<Value> {
        let lib_id = p
            .get("library_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
        let person_id = p
            .get("person_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
        let raw_asset_id = p
            .get("asset_id")
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
        let face_ordinal = p
            .get("face_ordinal")
            .and_then(Value::as_i64)
            .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
        let decision = p
            .get("decision")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;

        let mut db = self.db_lock();
        ensure_library(&db, lib_id)?;
        let tx = db.tx()?;
        let asset_id = resolve_alias(&tx, raw_asset_id)?;
        let now = Database::now();

        let (old_identity, obs_blob, obs_json): (String, Option<Vec<u8>>, String) = tx
            .query_row(
                "SELECT identity_id, embedding_blob, embedding_json FROM analysis_face_observations
                 WHERE asset_id = ?1 AND face_ordinal = ?2 AND library_id = ?3",
                params![asset_id, face_ordinal, lib_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?
            .ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?;

        match decision {
            "confirm" => {
                tx.execute(
                    "DELETE FROM analysis_face_rejections
                     WHERE asset_id = ?1 AND face_ordinal = ?2 AND rejected_identity_id = ?3",
                    params![asset_id, face_ordinal, person_id],
                )?;
                if old_identity != person_id {
                    tx.execute(
                        "UPDATE analysis_face_observations SET identity_id = ?1, is_user_confirmed = 1
                         WHERE asset_id = ?2 AND face_ordinal = ?3",
                        params![person_id, asset_id, face_ordinal],
                    )?;
                    recompute_identity_prototype(&tx, &old_identity, &now)?;
                } else {
                    tx.execute(
                        "UPDATE analysis_face_observations SET is_user_confirmed = 1
                         WHERE asset_id = ?1 AND face_ordinal = ?2",
                        params![asset_id, face_ordinal],
                    )?;
                }
                recompute_identity_prototype(&tx, person_id, &now)?;
                crate::semantic_tags::rebuild_asset_tags_fts(&tx, &asset_id)?;
            }
            "reject" => {
                if old_identity == person_id {
                    crate::faces_ops::batch_unassign_faces_detailed(
                        &tx,
                        lib_id,
                        person_id,
                        &[(asset_id.clone(), face_ordinal)],
                        &now,
                    )?;
                } else {
                    let rej_blob = match obs_blob {
                        Some(b) if !b.is_empty() => b,
                        _ => decode_embedding_fallback(None, &obs_json)
                            .map(|v| encode_vec_blob(&v))
                            .unwrap_or_default(),
                    };
                    tx.execute(
                        "INSERT OR REPLACE INTO analysis_face_rejections(
                            asset_id, face_ordinal, rejected_identity_id, embedding_blob, created_at
                         ) VALUES(?1, ?2, ?3, ?4, ?5)",
                        params![asset_id, face_ordinal, person_id, rej_blob, now],
                    )?;
                    // 否决同样立即更新人物负样本权重与自适应边界！
                    recompute_identity_prototype(&tx, person_id, &now)?;
                }
            }
            _ => return Err(anyhow!("INVALID_PARAMS")),
        }

        let (sample_count, negative_count): (i64, i64) = tx
            .query_row(
                "SELECT COALESCE(sample_count, 0), COALESCE(negative_count, 0)
                 FROM analysis_face_identities WHERE identity_id = ?1",
                [person_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?
            .unwrap_or((0, 0));
        tx.commit()?;

        Ok(json!({
            "person_id": person_id,
            "asset_id": asset_id,
            "decision": decision,
            "updated_sample_count": sample_count,
            "negative_count": negative_count,
            "prototype_updated": true
        }))
    }
}
