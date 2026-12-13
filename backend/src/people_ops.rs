use crate::{
    db::Database,
    engine::{asset_json_from_row, Engine},
    query_ops::{collect_json, ensure_library, ensure_library_conn, resolve_alias, ASSET_COLS, ASSET_JOIN, INSTANT_SQL},
    vault_ops::req_str,
};
use anyhow::{anyhow, ensure, Result};
use rusqlite::{params, OptionalExtension};
use serde_json::{json, Value};

impl Engine {
    /// 获取资源库下的人物聚类列表（含封面图、人脸框、照片数、收藏/隐藏状态，自动排除已删除与保险箱资产）。
    pub fn people_list(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let include_hidden = p.get("include_hidden").and_then(Value::as_bool).unwrap_or(false);
        self.with_read_conn(|conn| {
            ensure_library_conn(conn, lib_id)?;

            let sql = "WITH ranked_people AS (
                           SELECT i.identity_id,
                                  COALESCE(i.display_name, '人物 ' || substr(i.identity_id, 1, 6)) AS name,
                                  COALESCE(pr.is_favorite, 0) AS is_fav,
                                  COALESCE(pr.is_hidden, 0) AS is_hidden,
                                  COUNT(DISTINCT a.asset_id) AS cnt,
                                  COALESCE(
                                      (SELECT o_pref.asset_id
                                       FROM analysis_face_observations o_pref
                                       JOIN logical_assets a_pref ON a_pref.asset_id = o_pref.asset_id
                                       WHERE o_pref.identity_id = i.identity_id
                                         AND o_pref.asset_id = pr.cover_asset_id
                                         AND a_pref.is_deleted = 0
                                         AND a_pref.vault_state = 'none'
                                       LIMIT 1),
                                      (SELECT o_best.asset_id
                                       FROM analysis_face_observations o_best
                                       JOIN logical_assets a_best ON a_best.asset_id = o_best.asset_id
                                       WHERE o_best.identity_id = i.identity_id
                                         AND a_best.is_deleted = 0
                                         AND a_best.vault_state = 'none'
                                       ORDER BY COALESCE(o_best.is_user_confirmed, 0) DESC,
                                                COALESCE(o_best.quality_score, 0.0) DESC,
                                                o_best.confidence DESC
                                       LIMIT 1)
                                  ) AS cover_id
                           FROM analysis_face_identities i
                           JOIN analysis_face_observations o ON o.identity_id = i.identity_id
                           JOIN logical_assets a ON a.asset_id = o.asset_id
                           LEFT JOIN analysis_face_prefs pr ON pr.identity_id = i.identity_id
                           WHERE i.library_id = ?1 AND a.is_deleted = 0 AND a.vault_state = 'none'
                           GROUP BY i.identity_id
                           HAVING cnt > 0
                       )
                       SELECT rp.identity_id, rp.name, rp.is_fav, rp.is_hidden, rp.cnt, rp.cover_id,
                              (SELECT ob.bbox_json FROM analysis_face_observations ob
                               WHERE ob.identity_id = rp.identity_id AND ob.asset_id = rp.cover_id
                               ORDER BY COALESCE(ob.quality_score, 0.0) DESC LIMIT 1) AS cover_bbox
                       FROM ranked_people rp
                       ORDER BY rp.is_fav DESC, rp.cnt DESC, rp.identity_id ASC";
            let mut stmt = conn.prepare(sql)?;
            let mut people = Vec::new();
            let mut hidden_count = 0usize;
            let mut rows = stmt.query([lib_id])?;
            while let Some(row) = rows.next()? {
                let pid: String = row.get(0)?;
                let name: String = row.get(1)?;
                let is_fav = row.get::<_, i64>(2)? != 0;
                let is_hidden = row.get::<_, i64>(3)? != 0;
                let count: i64 = row.get(4)?;
                let cover_id: String = row.get(5)?;
                let bbox_raw: Option<String> = row.get(6)?;
                if is_hidden {
                    hidden_count += 1;
                    if !include_hidden {
                        continue;
                    }
                }
                let cover_bbox = bbox_raw
                    .and_then(|s| serde_json::from_str::<Value>(&s).ok())
                    .unwrap_or(Value::Null);
                people.push(json!({
                    "person_id": pid,
                    "name": name,
                    "is_favorite": is_fav,
                    "is_hidden": is_hidden,
                    "asset_count": count,
                    "cover_asset_id": cover_id,
                    "cover_bbox": cover_bbox
                }));
            }
            Ok(json!({ "people": people, "hidden_count": hidden_count }))
        })
    }

    /// 分页查询某人物下的全部可见资产（排除已删除与私密保险箱资产）。
    pub fn people_assets(&self, p: Value) -> Result<Value> {
        let lib_id = req_str(&p, "library_id")?;
        let person_id = req_str(&p, "person_id")?;
        let limit = p.get("limit").and_then(Value::as_i64).unwrap_or(200).clamp(1, 1000);
        let offset = p
            .get("cursor")
            .and_then(Value::as_str)
            .and_then(|s| s.parse::<i64>().ok())
            .unwrap_or(0)
            .max(0);
        self.with_read_conn(|conn| {
            ensure_library_conn(conn, lib_id)?;

            let total: i64 = conn.query_row(
                "SELECT COUNT(DISTINCT a.asset_id)
                 FROM analysis_face_observations o
                 JOIN logical_assets a ON a.asset_id = o.asset_id
                 WHERE o.identity_id = ?1 AND a.is_deleted = 0 AND a.vault_state = 'none'",
                [person_id],
                |r| r.get(0),
            )?;
            let sql = format!(
                "SELECT {ASSET_COLS} FROM logical_assets a {ASSET_JOIN}
                 WHERE a.is_deleted = 0 AND a.vault_state = 'none'
                   AND EXISTS (SELECT 1 FROM analysis_face_observations o WHERE o.asset_id = a.asset_id AND o.identity_id = ?1)
                 GROUP BY a.asset_id ORDER BY {INSTANT_SQL} DESC LIMIT ?2 OFFSET ?3"
            );
            let items = collect_json(conn, &sql, params![person_id, limit, offset], asset_json_from_row)?;
            let next_cursor = (!items.is_empty() && offset + (items.len() as i64) < total)
                .then(|| (offset + (items.len() as i64)).to_string());
            Ok(json!({ "items": items, "next_cursor": next_cursor, "total_count": total }))
        })
    }

    /// 更新人物偏好：收藏、取消收藏、隐藏、取消隐藏、恢复全部隐藏、自定义封面或重命名/合并。
    pub fn people_update(&self, p: Value) -> Result<Value> {
        let action = req_str(&p, "action")?;
        let now = Database::now();
        let mut db = self.db.lock().unwrap();

        if action == "unhide_all" {
            let lib_id = req_str(&p, "library_id")?;
            ensure_library(&db, lib_id)?;
            let updated = db.conn.execute(
                "UPDATE analysis_face_prefs SET is_hidden = 0, updated_at = ?1
                 WHERE identity_id IN (SELECT identity_id FROM analysis_face_identities WHERE library_id = ?2)",
                params![now, lib_id],
            )?;
            return Ok(json!({ "unhidden": updated }));
        }

        if action == "consolidate" {
            let lib_id = req_str(&p, "library_id")?;
            ensure_library(&db, lib_id)?;
            let tx = db.tx()?;
            let merged = crate::faces::consolidate_fragmented_identities(&tx, lib_id)?;
            tx.commit()?;
            return Ok(json!({ "merged_clusters": merged }));
        }

        let person_id = req_str(&p, "person_id")?;
        let exists = db
            .conn
            .query_row("SELECT 1 FROM analysis_face_identities WHERE identity_id = ?1", [person_id], |_| Ok(()))
            .optional()?
            .is_some();
        ensure!(exists, "ASSET_NOT_FOUND");

        match action {
            "favorite" | "unfavorite" => {
                let fav = i64::from(action == "favorite");
                db.conn.execute(
                    "INSERT INTO analysis_face_prefs(identity_id, is_favorite, is_hidden, updated_at)
                     VALUES(?1, ?2, 0, ?3)
                     ON CONFLICT(identity_id) DO UPDATE SET is_favorite = excluded.is_favorite, updated_at = excluded.updated_at",
                    params![person_id, fav, now],
                )?;
                Ok(json!({ "person_id": person_id, "is_favorite": fav != 0 }))
            }
            "hide" | "unhide" => {
                let hid = i64::from(action == "hide");
                db.conn.execute(
                    "INSERT INTO analysis_face_prefs(identity_id, is_favorite, is_hidden, updated_at)
                     VALUES(?1, 0, ?2, ?3)
                     ON CONFLICT(identity_id) DO UPDATE SET is_hidden = excluded.is_hidden, updated_at = excluded.updated_at",
                    params![person_id, hid, now],
                )?;
                Ok(json!({ "person_id": person_id, "is_hidden": hid != 0 }))
            }
            "set_cover" => {
                let raw_cover = req_str(&p, "cover_asset_id")?;
                let cover_id = resolve_alias(&db.conn, raw_cover)?;
                db.conn.execute(
                    "INSERT INTO analysis_face_prefs(identity_id, is_favorite, is_hidden, cover_asset_id, updated_at)
                     VALUES(?1, 0, 0, ?2, ?3)
                     ON CONFLICT(identity_id) DO UPDATE SET cover_asset_id = excluded.cover_asset_id, updated_at = excluded.updated_at",
                    params![person_id, cover_id, now],
                )?;
                Ok(json!({ "person_id": person_id, "cover_asset_id": cover_id }))
            }
            "rename" => {
                let name = req_str(&p, "name")?;
                let tx = db.tx()?;
                let final_id = crate::faces_ops::rename_identity_by_id(&tx, person_id, name, &now)?;
                tx.commit()?;
                Ok(json!({ "person_id": final_id, "name": name }))
            }
            "batch_unassign" => {
                let lib_id = req_str(&p, "library_id")?;
                ensure_library(&db, lib_id)?;
                let raw_items = p
                    .get("items")
                    .and_then(Value::as_array)
                    .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
                let mut pairs = Vec::with_capacity(raw_items.len());
                for item in raw_items {
                    let raw_aid = item
                        .get("asset_id")
                        .and_then(Value::as_str)
                        .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
                    let aid = resolve_alias(&db.conn, raw_aid)?;
                    let ord = if let Some(o) = item.get("face_ordinal").and_then(Value::as_i64) {
                        o
                    } else {
                        db.conn
                            .query_row(
                                "SELECT face_ordinal FROM analysis_face_observations
                                 WHERE asset_id = ?1 AND identity_id = ?2 LIMIT 1",
                                params![aid, person_id],
                                |r| r.get::<_, i64>(0),
                            )
                            .optional()?
                            .unwrap_or(0)
                    };
                    pairs.push((aid, ord));
                }
                let tx = db.tx()?;
                let (removed_count, created_ids, suspect_assets) =
                    crate::faces_ops::batch_unassign_faces_detailed(&tx, lib_id, person_id, &pairs, &now)?;
                tx.commit()?;
                Ok(json!({
                    "person_id": person_id,
                    "removed_count": removed_count,
                    "created_person_ids": created_ids,
                    "suspect_asset_ids": suspect_assets,
                    "prototype_updated": true
                }))
            }
            _ => Err(anyhow!("INVALID_PARAMS")),
        }
    }
}
