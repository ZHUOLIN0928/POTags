use crate::{
    db::Database,
    engine::Engine,
    eval::cosine_similarity,
    faces_ops::recompute_identity_prototype,
    query_ops::{ensure_library, resolve_alias},
};
use anyhow::{anyhow, Result};
use rusqlite::{params, OptionalExtension};
use serde_json::{json, Value};
use std::path::PathBuf;

/// Apple Photos 同款「确认更多照片」主动自标注闭环：
/// 1. `people.review_candidates`：筛出与目标人物原型相似度位于不确定灰区且未被否决的候选人脸；
/// 2. `people.review_decision`：确认后立即归入并重算归一化原型特征权重，否决后写入负样本排斥表。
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
        let max_sim = p.get("max_similarity").and_then(Value::as_f64).unwrap_or(0.85) as f32;

        let db = self.db.lock().unwrap();
        ensure_library(&db, lib_id)?;

        let proto_json: String = db
            .conn
            .query_row(
                "SELECT embedding_json FROM analysis_face_identities
                 WHERE identity_id = ?1 AND library_id = ?2",
                params![person_id, lib_id],
                |r| r.get(0),
            )
            .optional()?
            .ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?;
        let target_proto: Vec<f32> = serde_json::from_str(&proto_json)?;

        let mut stmt = db.conn.prepare(
            "SELECT o.asset_id, o.face_ordinal, o.identity_id, o.embedding_json, o.bbox_json,
                    a.primary_filename, r.abs_path, f.rel_path, COALESCE(i.user_labeled, 0)
             FROM analysis_face_observations o
             JOIN analysis_face_identities i ON i.identity_id = o.identity_id
             JOIN logical_assets a ON a.asset_id = o.asset_id
             LEFT JOIN file_instances f ON f.asset_id = o.asset_id AND f.role = 'primary'
             LEFT JOIN watch_roots r ON r.root_id = f.watch_root_id
             WHERE o.library_id = ?1
               AND o.identity_id != ?2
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
                row.get::<_, String>(3)?,
                row.get::<_, String>(4)?,
                row.get::<_, String>(5)?,
                row.get::<_, Option<String>>(6)?,
                row.get::<_, Option<String>>(7)?,
                row.get::<_, i64>(8)?,
            ))
        })?;

        for row in rows {
            let (asset_id, face_ordinal, cur_id, emb_json, bbox_json, fname, root_abs, rel, user_labeled) = row?;
            if user_labeled != 0 {
                continue;
            }
            let Ok(emb) = serde_json::from_str::<Vec<f32>>(&emb_json) else {
                continue;
            };
            let Some(sim) = cosine_similarity(&target_proto, &emb) else {
                continue;
            };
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

        let mut db = self.db.lock().unwrap();
        ensure_library(&db, lib_id)?;
        let tx = db.tx()?;
        let asset_id = resolve_alias(&tx, raw_asset_id)?;
        let now = Database::now();

        let old_identity: String = tx
            .query_row(
                "SELECT identity_id FROM analysis_face_observations
                 WHERE asset_id = ?1 AND face_ordinal = ?2 AND library_id = ?3",
                params![asset_id, face_ordinal, lib_id],
                |r| r.get(0),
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
                        "UPDATE analysis_face_observations SET identity_id = ?1
                         WHERE asset_id = ?2 AND face_ordinal = ?3",
                        params![person_id, asset_id, face_ordinal],
                    )?;
                    recompute_identity_prototype(&tx, &old_identity, &now)?;
                    recompute_identity_prototype(&tx, person_id, &now)?;
                }
            }
            "reject" => {
                tx.execute(
                    "INSERT OR REPLACE INTO analysis_face_rejections(
                        asset_id, face_ordinal, rejected_identity_id, created_at
                     ) VALUES(?1, ?2, ?3, ?4)",
                    params![asset_id, face_ordinal, person_id, now],
                )?;
            }
            _ => return Err(anyhow!("INVALID_PARAMS")),
        }

        let sample_count: i64 = tx
            .query_row(
                "SELECT COALESCE(sample_count, 0) FROM analysis_face_identities WHERE identity_id = ?1",
                [person_id],
                |r| r.get(0),
            )
            .optional()?
            .unwrap_or(0);
        tx.commit()?;

        Ok(json!({
            "person_id": person_id,
            "asset_id": asset_id,
            "decision": decision,
            "updated_sample_count": sample_count,
            "prototype_updated": decision == "confirm"
        }))
    }
}
