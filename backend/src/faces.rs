use crate::db::Database;
#[cfg(target_os = "macos")]
use crate::engine::uuid;
use crate::face_model::{dot_normalized, encode_vec_blob};
#[cfg(target_os = "macos")]
use crate::face_model::{load_candidate_models, score_face_against_identity, MARGIN_MIN_GAP, MIN_QUALITY_FOR_SEED};
use anyhow::Result;
use rusqlite::{Connection, Transaction};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

pub use crate::faces_ops::set_face_identity_label;

/// 人物余弦聚类基准阈值（可通过环境变量 `POTAGS_FACE_THRESHOLD` 微调）。
/// 配合同图互斥 + 多子原型一致性 + Top1-Top2 Margin + 负原型排斥 + 二阶互近邻凝聚，默认 0.50 严格抑制误并同时显著减少手动合并。
pub fn face_cluster_threshold() -> f32 {
    std::env::var("POTAGS_FACE_THRESHOLD")
        .ok()
        .and_then(|v| v.parse::<f32>().ok())
        .filter(|v| (0.2..=0.95).contains(v))
        .unwrap_or(0.50)
}

#[cfg(target_os = "macos")]
pub fn assign_face_identity(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    ordinal: usize,
    face: &crate::onnx_analysis::FaceEmbedding,
) -> Result<String> {
    let mut ids = assign_face_identities_for_asset(tx, library_id, asset_id, std::slice::from_ref(face), ordinal)?;
    Ok(ids.pop().unwrap_or_default())
}

#[cfg(target_os = "macos")]
pub fn assign_face_identities_for_asset(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    faces: &[crate::onnx_analysis::FaceEmbedding],
    start_ordinal: usize,
) -> Result<Vec<String>> {
    if faces.is_empty() {
        return Ok(Vec::new());
    }
    let mut candidates = load_candidate_models(tx, library_id, "", -1)?;
    assign_face_identities_with_cache(tx, library_id, asset_id, faces, start_ordinal, &mut candidates)
}

#[cfg(target_os = "macos")]
fn select_best_identity_excluding<'a>(
    face_emb: &[f32],
    face_quality: f32,
    candidates: &'a [crate::face_model::IdentityModel],
    excluded: &HashSet<&str>,
    base_threshold: f32,
) -> Option<&'a crate::face_model::IdentityModel> {
    let mut best: Option<(&'a crate::face_model::IdentityModel, crate::face_model::MatchDecision)> = None;
    let mut second_score = f32::NEG_INFINITY;
    for model in candidates {
        if !excluded.is_empty() && excluded.contains(model.identity_id.as_str()) {
            continue;
        }
        let Some(dec) = score_face_against_identity(face_emb, face_quality, model, base_threshold) else {
            continue;
        };
        if let Some((_, cur)) = best {
            if dec.score > cur.score {
                second_score = cur.score;
                best = Some((model, dec));
            } else if dec.score > second_score {
                second_score = dec.score;
            }
        } else {
            best = Some((model, dec));
        }
    }
    let (winner, dec) = best?;
    if dec.score < dec.eff_threshold {
        return None;
    }
    if second_score.is_finite()
        && second_score >= base_threshold - 0.06
        && (dec.score - second_score) < MARGIN_MIN_GAP
    {
        return None;
    }
    Some(winner)
}

#[cfg(target_os = "macos")]
pub fn assign_face_identities_with_cache(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    faces: &[crate::onnx_analysis::FaceEmbedding],
    start_ordinal: usize,
    candidates: &mut Vec<crate::face_model::IdentityModel>,
) -> Result<Vec<String>> {
    use rusqlite::params;

    if faces.is_empty() {
        return Ok(Vec::new());
    }
    let mut rejected_by_ord: HashMap<i64, HashSet<String>> = HashMap::new();
    {
        let mut stmt = tx.prepare_cached(
            "SELECT face_ordinal, rejected_identity_id FROM analysis_face_rejections WHERE asset_id = ?1",
        )?;
        let rows = stmt.query_map([asset_id], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))?;
        for row in rows {
            let (ord, rej_id) = row?;
            rejected_by_ord.entry(ord).or_default().insert(rej_id);
        }
    }
    let mut existing_obs: Vec<(i64, String)> = Vec::new();
    {
        let mut stmt = tx.prepare_cached(
            "SELECT face_ordinal, identity_id FROM analysis_face_observations WHERE asset_id = ?1",
        )?;
        let rows = stmt.query_map([asset_id], |r| Ok((r.get::<_, i64>(0)?, r.get::<_, String>(1)?)))?;
        for row in rows {
            existing_obs.push(row?);
        }
    }

    let threshold = face_cluster_threshold();
    let now = Database::now();
    let mut assigned_ids = Vec::with_capacity(faces.len());
    let mut same_asset_identities: HashSet<String> = HashSet::new();
    let mut dirty_identities: HashSet<String> = HashSet::new();

    for (offset, face) in faces.iter().enumerate() {
        let ordinal = start_ordinal + offset;
        let ord_i64 = ordinal as i64;
        let quality = face.quality_score.clamp(0.0, 1.0);
        let emb_blob = encode_vec_blob(&face.embedding);
        let emb_json = serde_json::to_string(&face.embedding)?;

        // 构造当前脸的互斥/拒斥集合：仅存在排除项时才做子集过滤，单人新照片零克隆直接复用全库模型切片
        let mut excluded: HashSet<&str> = HashSet::new();
        for id in &same_asset_identities {
            excluded.insert(id.as_str());
        }
        for (obs_ord, obs_id) in &existing_obs {
            if *obs_ord != ord_i64 {
                excluded.insert(obs_id.as_str());
            }
        }
        if let Some(rejs) = rejected_by_ord.get(&ord_i64) {
            for id in rejs {
                excluded.insert(id.as_str());
            }
        }
        let matched: Option<(String, i64)> =
            select_best_identity_excluding(&face.embedding, quality, candidates, &excluded, threshold)
                .map(|w| (w.identity_id.clone(), w.sample_count));

        let identity_id = if let Some((ref win_id, _)) = matched {
            win_id.clone()
        } else {
            let identity_id = format!("person-auto-{}", uuid());
            tx.execute(
                "INSERT INTO analysis_face_identities(
                    identity_id, library_id, embedding_json, embedding_blob, sample_count, created_at, updated_at
                 ) VALUES(?1, ?2, ?3, ?4, 1, ?5, ?5)",
                params![identity_id, library_id, emb_json, emb_blob, now],
            )?;
            candidates.push(crate::face_model::IdentityModel {
                identity_id: identity_id.clone(),
                main_proto: face.embedding.clone(),
                sub_protos: Vec::new(),
                neg_protos: Vec::new(),
                adaptive_threshold: None,
                sample_count: 1,
                user_labeled: false,
            });
            identity_id
        };

        let bbox = json!({
            "x": face.x, "y": face.y, "width": face.width, "height": face.height,
            "quality": (quality * 1000.0).round() / 1000.0
        });
        tx.execute(
            "INSERT OR REPLACE INTO analysis_face_observations(
                asset_id, face_ordinal, library_id, identity_id, embedding_json, embedding_blob,
                bbox_json, confidence, quality_score, is_user_confirmed, created_at
             ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 0, ?10)",
            params![
                asset_id,
                ord_i64,
                library_id,
                identity_id,
                emb_json,
                emb_blob,
                bbox.to_string(),
                face.confidence,
                quality,
                now
            ],
        )?;

        if let Some((_, win_samples)) = matched {
            if quality >= MIN_QUALITY_FOR_SEED || win_samples < 3 {
                dirty_identities.insert(identity_id.clone());
            } else {
                tx.execute(
                    "UPDATE analysis_face_identities SET sample_count = sample_count + 1, updated_at = ?1 WHERE identity_id = ?2",
                    params![now, identity_id],
                )?;
            }
            if let Some(slot) = candidates.iter_mut().find(|c| c.identity_id == identity_id) {
                slot.sample_count += 1;
            }
        }
        same_asset_identities.insert(identity_id.clone());
        assigned_ids.push(identity_id);
    }

    for identity_id in dirty_identities {
        crate::faces_ops::recompute_identity_prototype(tx, &identity_id, &now)?;
        if let Some(refreshed) = crate::face_model::load_single_identity_model(tx, &identity_id)? {
            if let Some(slot) = candidates.iter_mut().find(|c| c.identity_id == identity_id) {
                *slot = refreshed;
            }
        }
    }

    Ok(assigned_ids)
}

/// 自动批处理节流凝聚：小库立即凝聚；大库（人物簇 > 200）每 8 个含新人脸批次才执行一次全量两两凝聚，
/// 避免 65k 建库期间在写事务内高频 O(n^2) 扫描。显式调用 `people.update(action: "consolidate")` 仍走全量路径。
pub(crate) fn maybe_consolidate_fragmented_identities(tx: &Transaction<'_>, library_id: &str) -> Result<usize> {
    use std::sync::atomic::{AtomicUsize, Ordering};
    static BATCH_COUNTER: AtomicUsize = AtomicUsize::new(0);
    let cnt: i64 = tx
        .query_row(
            "SELECT COUNT(*) FROM analysis_face_identities WHERE library_id = ?1",
            [library_id],
            |r| r.get(0),
        )
        .unwrap_or(0);
    if cnt > 200 && BATCH_COUNTER.fetch_add(1, Ordering::Relaxed) % 8 != 0 {
        return Ok(0);
    }
    consolidate_fragmented_identities(tx, library_id)
}

/// 保守二阶互近邻全连接凝聚：在不误并的前提下自动合并高置信碎片簇，减少用户手动合并次数。
pub fn consolidate_fragmented_identities(tx: &Transaction<'_>, library_id: &str) -> Result<usize> {
    let base = face_cluster_threshold();
    let main_req = (base + 0.05).clamp(0.50, 0.72);
    let cross_min_req = (base - 0.03).clamp(0.42, 0.64);

    let ids: Vec<String> = {
        let mut stmt = tx.prepare(
            "SELECT identity_id FROM analysis_face_identities
             WHERE library_id = ?1 ORDER BY user_labeled DESC, sample_count DESC, updated_at DESC LIMIT 1200",
        )?;
        let rows = stmt
            .query_map([library_id], |r| r.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };
    if ids.len() < 2 {
        return Ok(0);
    }

    // 双向硬排斥对：若簇 A 中有人脸被标记为明确不属于簇 B（或反向），禁止自动合并 A 与 B
    let rejected_pairs_raw: Vec<(String, String)> = {
        let mut stmt = tx.prepare(
            "SELECT DISTINCT o.identity_id, r.rejected_identity_id
             FROM analysis_face_rejections r
             JOIN analysis_face_observations o
               ON o.asset_id = r.asset_id AND o.face_ordinal = r.face_ordinal
             WHERE o.library_id = ?1",
        )?;
        let rows = stmt
            .query_map([library_id], |row| {
                Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        rows
    };
    let rejected_cluster_pairs: HashSet<(&str, &str)> = rejected_pairs_raw
        .iter()
        .flat_map(|(cur, rej)| [(cur.as_str(), rej.as_str()), (rej.as_str(), cur.as_str())])
        .collect();

    // 批量加载全部人物模型、负原型与 asset 集合（3 条 SQL 替代原先 3600+ 次 N+1 查询）
    let mut neg_by_id: HashMap<String, Vec<Vec<f32>>> = HashMap::new();
    {
        let mut neg_stmt = tx.prepare(
            "SELECT r.rejected_identity_id, r.embedding_blob, o.embedding_blob, o.embedding_json
             FROM analysis_face_rejections r
             JOIN analysis_face_identities i ON i.identity_id = r.rejected_identity_id
             LEFT JOIN analysis_face_observations o
               ON o.asset_id = r.asset_id AND o.face_ordinal = r.face_ordinal
             WHERE i.library_id = ?1",
        )?;
        let rows = neg_stmt.query_map([library_id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, Option<Vec<u8>>>(1)?,
                r.get::<_, Option<Vec<u8>>>(2)?,
                r.get::<_, Option<String>>(3)?,
            ))
        })?;
        for row in rows {
            let (id, rb, ob, oj) = row?;
            if let Some(v) = rb
                .as_deref()
                .and_then(crate::face_model::decode_vec_blob)
                .or_else(|| ob.as_deref().and_then(crate::face_model::decode_vec_blob))
                .or_else(|| oj.as_deref().and_then(|s| serde_json::from_str::<Vec<f32>>(s).ok()))
            {
                neg_by_id.entry(id).or_default().push(v);
            }
        }
    }

    let mut assets_by_id: HashMap<String, HashSet<String>> = HashMap::new();
    {
        let mut obs_stmt = tx.prepare(
            "SELECT identity_id, asset_id FROM analysis_face_observations WHERE library_id = ?1",
        )?;
        let rows = obs_stmt.query_map([library_id], |r| {
            Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
        })?;
        for row in rows {
            let (iid, aid) = row?;
            assets_by_id.entry(iid).or_default().insert(aid);
        }
    }

    let mut models = Vec::with_capacity(ids.len());
    {
        let id_set: HashSet<&str> = ids.iter().map(String::as_str).collect();
        let mut id_stmt = tx.prepare(
            "SELECT identity_id, embedding_blob, embedding_json, sub_prototypes_blob,
                    adaptive_threshold, sample_count, COALESCE(user_labeled, 0)
             FROM analysis_face_identities
             WHERE library_id = ?1
             ORDER BY user_labeled DESC, sample_count DESC, updated_at DESC LIMIT 1200",
        )?;
        let rows = id_stmt.query_map([library_id], |r| {
            Ok((
                r.get::<_, String>(0)?,
                r.get::<_, Option<Vec<u8>>>(1)?,
                r.get::<_, String>(2)?,
                r.get::<_, Option<Vec<u8>>>(3)?,
                r.get::<_, Option<f32>>(4)?,
                r.get::<_, i64>(5)?,
                r.get::<_, i64>(6)?,
            ))
        })?;
        for row in rows {
            let (id, emb_blob, emb_json, sub_blob, adaptive_threshold, sample_count, labeled) = row?;
            if !id_set.contains(id.as_str()) || !assets_by_id.contains_key(&id) {
                continue;
            }
            let Some(main_proto) =
                crate::face_model::decode_embedding_fallback(emb_blob.as_deref(), &emb_json)
            else {
                continue;
            };
            models.push(crate::face_model::IdentityModel {
                sub_protos: crate::face_model::decode_sub_protos(sub_blob.as_deref()),
                neg_protos: neg_by_id.remove(&id).unwrap_or_default(),
                identity_id: id,
                main_proto,
                adaptive_threshold,
                sample_count,
                user_labeled: labeled != 0,
            });
        }
    }

    let n = models.len();
    if n < 2 {
        return Ok(0);
    }

    let mut best_neighbor: Vec<Option<(usize, f32)>> = vec![None; n];
    for i in 0..n {
        for j in 0..n {
            if i == j {
                continue;
            }
            let (a, b) = (&models[i], &models[j]);
            if a.user_labeled && b.user_labeled {
                continue;
            }
            let Some(main_sim) = dot_normalized(&a.main_proto, &b.main_proto) else {
                continue;
            };
            let mut req = main_req
                .max(a.adaptive_threshold.unwrap_or(0.0))
                .max(b.adaptive_threshold.unwrap_or(0.0));
            if !a.user_labeled && !b.user_labeled && a.sample_count >= 5 && b.sample_count >= 5 {
                req = req.max(main_req + 0.04);
            }
            if main_sim < req {
                continue;
            }
            if rejected_cluster_pairs.contains(&(a.identity_id.as_str(), b.identity_id.as_str())) {
                continue;
            }
            if let (Some(sa), Some(sb)) = (assets_by_id.get(&a.identity_id), assets_by_id.get(&b.identity_id)) {
                if !sa.is_disjoint(sb) {
                    continue;
                }
            }
            let pb = if b.sub_protos.is_empty() { std::slice::from_ref(&b.main_proto) } else { &b.sub_protos };
            let pa = if a.sub_protos.is_empty() { std::slice::from_ref(&a.main_proto) } else { &a.sub_protos };
            if a.neg_protos.iter().any(|neg| {
                dot_normalized(neg, &b.main_proto).unwrap_or(0.0) >= 0.42
                    || pb.iter().any(|vb| dot_normalized(neg, vb).unwrap_or(0.0) >= 0.44)
            }) || b.neg_protos.iter().any(|neg| {
                dot_normalized(neg, &a.main_proto).unwrap_or(0.0) >= 0.42
                    || pa.iter().any(|va| dot_normalized(neg, va).unwrap_or(0.0) >= 0.44)
            }) {
                continue;
            }
            let mut sum_cross = 0.0f32;
            let mut max_cross = f32::NEG_INFINITY;
            let mut pair_cnt = 0usize;
            for va in pa {
                for vb in pb {
                    if let Some(s) = dot_normalized(va, vb) {
                        sum_cross += s;
                        max_cross = max_cross.max(s);
                        pair_cnt += 1;
                    }
                }
            }
            if pair_cnt == 0 || (sum_cross / pair_cnt as f32) < cross_min_req || max_cross < main_req - 0.04 {
                continue;
            }
            if best_neighbor[i].map(|(_, s)| main_sim > s).unwrap_or(true) {
                best_neighbor[i] = Some((j, main_sim));
            }
        }
    }

    let now = Database::now();
    let mut merged_nodes = HashSet::new();
    let mut merged_count = 0usize;
    for i in 0..n {
        if merged_nodes.contains(&i) {
            continue;
        }
        let Some((j, _)) = best_neighbor[i] else {
            continue;
        };
        if j <= i || merged_nodes.contains(&j) {
            continue;
        }
        if best_neighbor[j].map(|(k, _)| k == i).unwrap_or(false) {
            let (keep_idx, drop_idx) = if (models[i].user_labeled, models[i].sample_count)
                >= (models[j].user_labeled, models[j].sample_count)
            {
                (i, j)
            } else {
                (j, i)
            };
            crate::faces_ops::merge_cluster_into(
                tx,
                &models[drop_idx].identity_id,
                &models[keep_idx].identity_id,
                &now,
            )?;
            merged_nodes.insert(i);
            merged_nodes.insert(j);
            merged_count += 1;
        }
    }
    Ok(merged_count)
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

#[cfg(test)]
mod tests {
    #[cfg(target_os = "macos")]
    use super::*;
    #[cfg(target_os = "macos")]
    use crate::Engine;

    #[cfg(target_os = "macos")]
    fn mk_face(emb: Vec<f32>, quality: f32) -> crate::onnx_analysis::FaceEmbedding {
        crate::onnx_analysis::FaceEmbedding {
            confidence: 0.95,
            x: 0.1,
            y: 0.2,
            width: 0.2,
            height: 0.2,
            embedding: emb,
            quality_score: quality,
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn same_photo_cannot_link_and_negative_feedback_repels_lookalikes() {
        let engine = Engine::memory().unwrap();
        let (person_a, diff_id) = {
            let mut db = engine.db.lock().unwrap();
            db.insert_library("lib-test", "face test").unwrap();
            let now = Database::now();
            for aid in ["asset-1", "asset-2", "asset-3", "asset-4"] {
                db.conn
                    .execute(
                        "INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename, imported_at, updated_at)
                         VALUES(?1, 'lib-test', 'photo', ?2, ?3, ?3)",
                        rusqlite::params![aid, format!("{aid}.jpg"), now],
                    )
                    .unwrap();
            }
            let tx = db.tx().unwrap();
            // 同图两张相似度高于阈值(0.65 > 0.46)的人脸必须互斥（Cannot-Link），不得归入同一个人
            let a1 = assign_face_identity(&tx, "lib-test", "asset-1", 0, &mk_face(vec![1.0, 0.0, 0.0], 0.9)).unwrap();
            let co_face = assign_face_identity(&tx, "lib-test", "asset-1", 1, &mk_face(vec![0.65, 0.76, 0.0], 0.9)).unwrap();
            assert_ne!(a1, co_face, "同一照片内两张脸禁止归为同一人物");

            // 不同照片的同一个人正常聚类（与 a1 余弦 0.98，与 co_face 余弦 0.79，Margin 0.19 >= 0.05）
            let a2 = assign_face_identity(&tx, "lib-test", "asset-2", 0, &mk_face(vec![0.98, 0.20, 0.0], 0.9)).unwrap();
            assert_eq!(a1, a2);

            // 一个边界相似的错人（先独立成簇，随后模拟误归入再移出）
            let impostor = assign_face_identity(&tx, "lib-test", "asset-3", 0, &mk_face(vec![0.62, 0.0, 0.785], 0.85)).unwrap();
            let b_other = assign_face_identity(&tx, "lib-test", "asset-4", 0, &mk_face(vec![0.0, 0.0, 1.0], 0.9)).unwrap();
            tx.commit().unwrap();
            (a1, (impostor, b_other))
        };

        // 把 asset-2 强制标记为 person A，把 asset-3 强制归并后移除（模拟用户移除错误人物）
        engine
            .upsert_signal(json!({
                "asset_id": "asset-1",
                "signal_type": "face_summary",
                "extractor_name": "user_identity_label",
                "extractor_version": "1",
                "payload_json": {"face_ordinal": 0, "display_name": "张三"}
            }))
            .unwrap();
        // 先手动把 asset-3 错放进张三，再 unassign 移除
        engine
            .upsert_signal(json!({
                "asset_id": "asset-3",
                "signal_type": "face_summary",
                "extractor_name": "user_identity_label",
                "extractor_version": "1",
                "payload_json": {"action": "reassign", "face_ordinal": 0, "target_identity_id": person_a}
            }))
            .unwrap();
        engine
            .upsert_signal(json!({
                "asset_id": "asset-3",
                "signal_type": "face_summary",
                "extractor_name": "user_identity_label",
                "extractor_version": "1",
                "payload_json": {"action": "unassign", "face_ordinal": 0}
            }))
            .unwrap();

        // 验证：移除错误人脸后，张三记录了负原型并更新了自适应阈值；再来一张与错脸极相似的新照片绝不会被吸回张三！
        {
            let mut db = engine.db.lock().unwrap();
            let now = Database::now();
            let (neg_cnt, adapt_th): (i64, Option<f32>) = db
                .conn
                .query_row(
                    "SELECT negative_count, adaptive_threshold FROM analysis_face_identities WHERE identity_id = ?1",
                    [&person_a],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .unwrap();
            assert!(neg_cnt >= 1, "移除错误人物后必须更新负样本计数");
            assert!(adapt_th.is_some(), "移除接近边界的错脸后应更新自适应阈值");

            db.conn
                .execute(
                    "INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename, imported_at, updated_at)
                     VALUES('asset-5', 'lib-test', 'photo', 'asset-5.jpg', ?1, ?1)",
                    [now],
                )
                .unwrap();
            let tx = db.tx().unwrap();
            let new_impostor = assign_face_identity(&tx, "lib-test", "asset-5", 0, &mk_face(vec![0.63, 0.0, 0.776], 0.85)).unwrap();
            tx.commit().unwrap();
            assert_ne!(new_impostor, person_a, "负原型权重应拦截与被移出错脸高度相似的新照片");
        }

        // 顺带验证合并与 people.update rename 修复
        let renamed = engine
            .people_update(json!({
                "action": "rename",
                "person_id": diff_id.1,
                "name": "李四"
            }))
            .unwrap();
        assert_eq!(renamed["name"], "李四");
    }
}
