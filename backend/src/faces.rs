#[cfg(target_os = "macos")]
use crate::db::Database;
#[cfg(target_os = "macos")]
use crate::engine::uuid;
use anyhow::Result;
use rusqlite::{Connection, Transaction};
use serde_json::{json, Value};

pub use crate::faces_ops::set_face_identity_label;

/// 人物余弦聚类阈值（可通过环境变量 `POTAGS_FACE_THRESHOLD` 微调，默认 0.52）
pub fn face_cluster_threshold() -> f32 {
    std::env::var("POTAGS_FACE_THRESHOLD")
        .ok()
        .and_then(|v| v.parse::<f32>().ok())
        .filter(|v| (0.2..=0.95).contains(v))
        .unwrap_or(0.52)
}

#[cfg(target_os = "macos")]
pub fn assign_face_identity(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    ordinal: usize,
    face: &crate::onnx_analysis::FaceEmbedding,
) -> Result<String> {
    use rusqlite::params;
    let candidates = {
        let mut stmt = tx.prepare(
            "SELECT i.identity_id, i.embedding_json, i.sample_count
             FROM analysis_face_identities i
             WHERE i.library_id = ?1
               AND NOT EXISTS (
                   SELECT 1 FROM analysis_face_rejections r
                   WHERE r.asset_id = ?2 AND r.face_ordinal = ?3 AND r.rejected_identity_id = i.identity_id
               )",
        )?;
        let rows = stmt
            .query_map(params![library_id, asset_id, ordinal as i64], |row| {
                Ok((
                    row.get::<_, String>(0)?,
                    row.get::<_, String>(1)?,
                    row.get::<_, i64>(2)?,
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };

    let mut best: Option<(String, Vec<f32>, i64, f32)> = None;
    for (identity_id, embedding_json, sample_count) in candidates {
        let embedding: Vec<f32> = serde_json::from_str(&embedding_json)?;
        if let Some(similarity) = crate::eval::cosine_similarity(&face.embedding, &embedding) {
            if best.as_ref().map(|item| similarity > item.3).unwrap_or(true) {
                best = Some((identity_id, embedding, sample_count, similarity));
            }
        }
    }

    let now = Database::now();
    let threshold = face_cluster_threshold();
    let identity_id = if let Some((identity_id, mut prototype, sample_count, _)) =
        best.filter(|item| item.3 >= threshold)
    {
        let next_count = sample_count + 1;
        for (current, sample) in prototype.iter_mut().zip(&face.embedding) {
            *current = (*current * sample_count as f32 + *sample) / next_count as f32;
        }
        normalize_prototype(&mut prototype);
        tx.execute(
            "UPDATE analysis_face_identities SET embedding_json = ?1, sample_count = ?2, updated_at = ?3 WHERE identity_id = ?4",
            params![serde_json::to_string(&prototype)?, next_count, now, identity_id],
        )?;
        identity_id
    } else {
        let identity_id = format!("person-auto-{}", uuid());
        tx.execute(
            "INSERT INTO analysis_face_identities(identity_id, library_id, embedding_json, sample_count, created_at, updated_at)
             VALUES(?1, ?2, ?3, 1, ?4, ?4)",
            params![identity_id, library_id, serde_json::to_string(&face.embedding)?, now],
        )?;
        identity_id
    };

    let bbox = json!({"x": face.x, "y": face.y, "width": face.width, "height": face.height});
    tx.execute(
        "INSERT OR REPLACE INTO analysis_face_observations(
            asset_id, face_ordinal, library_id, identity_id, embedding_json, bbox_json, confidence, created_at
         ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
        params![
            asset_id,
            ordinal as i64,
            library_id,
            identity_id,
            serde_json::to_string(&face.embedding)?,
            bbox.to_string(),
            face.confidence,
            now
        ],
    )?;
    Ok(identity_id)
}

pub fn hydrate_face_signal(conn: &Connection, asset_id: &str, signals: &mut [Value]) -> Result<()> {
    for signal in signals.iter_mut() {
        if signal["extractor_name"] != "yunet_sface" {
            continue;
        }
        let Some(faces) = signal["payload_json"]["faces"].as_array_mut() else {
            continue;
        };
        let mut labels = conn.prepare(
            "SELECT o.face_ordinal, i.identity_id, i.display_name
             FROM analysis_face_observations o
             JOIN analysis_face_identities i USING(identity_id)
             WHERE o.asset_id = ?1",
        )?;
        let rows = labels.query_map([asset_id], |r| {
            Ok((r.get::<_, usize>(0)?, r.get::<_, String>(1)?, r.get::<_, Option<String>>(2)?))
        })?;
        for row in rows {
            let (ordinal, identity, name) = row?;
            if let Some(face) = faces.get_mut(ordinal) {
                face["identity_id"] = json!(identity);
                face["display_name"] = json!(name);
            }
        }
    }
    Ok(())
}

pub(crate) fn normalize_prototype(prototype: &mut [f32]) {
    let norm = prototype.iter().map(|v| v * v).sum::<f32>().sqrt();
    if norm > 0.0 {
        prototype.iter_mut().for_each(|v| *v /= norm);
    }
}

#[cfg(test)]
mod tests {
    #[cfg(target_os = "macos")]
    use super::*;
    #[cfg(target_os = "macos")]
    use crate::Engine;

    #[cfg(target_os = "macos")]
    #[test]
    fn nearby_embeddings_cluster_unassign_reassign_and_merge_by_id() {
        let engine = Engine::memory().unwrap();
        let (first_id, diff_id) = {
            let mut db = engine.db.lock().unwrap();
            db.insert_library("lib-test", "face test").unwrap();
            db.conn
                .execute(
                    "INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename, imported_at, updated_at)
                     VALUES('asset-test', 'lib-test', 'photo', 'photo.jpg', ?1, ?1)",
                    [Database::now()],
                )
                .unwrap();
            let tx = db.tx().unwrap();
            let first = crate::onnx_analysis::FaceEmbedding { confidence: 0.95, x: 0.1, y: 0.2, width: 0.2, height: 0.2, embedding: vec![1.0, 0.0] };
            let second = crate::onnx_analysis::FaceEmbedding { confidence: 0.96, x: 0.2, y: 0.2, width: 0.2, height: 0.2, embedding: vec![0.999, 0.01] };
            let different = crate::onnx_analysis::FaceEmbedding { confidence: 0.94, x: 0.4, y: 0.2, width: 0.2, height: 0.2, embedding: vec![0.0, 1.0] };
            let f_id = assign_face_identity(&tx, "lib-test", "asset-test", 0, &first).unwrap();
            let s_id = assign_face_identity(&tx, "lib-test", "asset-test", 1, &second).unwrap();
            let d_id = assign_face_identity(&tx, "lib-test", "asset-test", 2, &different).unwrap();
            assert_eq!(f_id, s_id);
            assert_ne!(f_id, d_id);
            tx.commit().unwrap();
            (f_id, d_id)
        };

        engine
            .upsert_signal(json!({
                "asset_id": "asset-test",
                "signal_type": "face_summary",
                "extractor_name": "user_identity_label",
                "extractor_version": "1",
                "text_summary": "person A",
                "payload_json": {"face_ordinal": 0, "display_name": "person A"}
            }))
            .unwrap();

        engine
            .upsert_signal(json!({
                "asset_id": "asset-test",
                "signal_type": "face_summary",
                "extractor_name": "user_identity_label",
                "extractor_version": "1",
                "payload_json": {"action": "unassign", "face_ordinal": 1}
            }))
            .unwrap();
        let split_id: String = engine
            .db
            .lock()
            .unwrap()
            .conn
            .query_row("SELECT identity_id FROM analysis_face_observations WHERE asset_id='asset-test' AND face_ordinal=1", [], |r| r.get(0))
            .unwrap();
        assert_ne!(split_id, first_id);

        engine
            .upsert_signal(json!({
                "asset_id": "asset-test",
                "signal_type": "face_summary",
                "extractor_name": "user_identity_label",
                "extractor_version": "1",
                "payload_json": {"action": "merge_identities", "source_identity_id": split_id, "target_identity_id": diff_id}
            }))
            .unwrap();
        let merged_id: String = engine
            .db
            .lock()
            .unwrap()
            .conn
            .query_row("SELECT identity_id FROM analysis_face_observations WHERE asset_id='asset-test' AND face_ordinal=1", [], |r| r.get(0))
            .unwrap();
        assert_eq!(merged_id, diff_id);
    }
}
