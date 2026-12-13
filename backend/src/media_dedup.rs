use crate::media_quality::MediaFingerprint;
use anyhow::Result;
use rusqlite::{params, OptionalExtension, Transaction};
use serde_json::json;
use std::collections::HashMap;

pub(crate) const PHASH_NEAR_MAX_DIST: u32 = 10;
const DHASH_NEAR_MAX_DIST: u32 = 12;
const EXACT_HASH_MAX_DIST: u32 = 2;
const SEMANTIC_NEAR_MIN_COSINE: f32 = 0.85;

fn is_informative_hash(h: u64) -> bool {
    let ones = h.count_ones();
    (4..=60).contains(&ones)
}

pub(crate) fn recompute_duplicate_groups(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    fp: &MediaFingerprint,
    now: &str,
) -> Result<()> {
    let peers = load_library_fingerprints(tx, library_id)?;
    let my_b3 = load_primary_blake3(tx, asset_id)?;
    let my_vec = load_semantic_vec(tx, asset_id)?;
    let my_hash_informative = is_informative_hash(fp.phash_u64) && is_informative_hash(fp.dhash_u64);
    let mut matched_ids = vec![asset_id.to_string()];
    let mut best_kind = "near";
    let mut best_sim: f32 = 0.0;
    let mut existing_group: Option<String> = None;

    for peer in &peers {
        if peer.asset_id == asset_id {
            continue;
        }
        let p_dist = (fp.phash_u64 ^ peer.phash_u64).count_ones();
        let d_dist = (fp.dhash_u64 ^ peer.dhash_u64).count_ones();
        let exact_b3 = my_b3.is_some() && my_b3 == peer.blake3;
        let both_informative =
            my_hash_informative && is_informative_hash(peer.phash_u64) && is_informative_hash(peer.dhash_u64);
        let semantic_ok = match (&my_vec, &peer.semantic_vec) {
            (Some(a), Some(b)) => crate::siglip2::dot_product(a, b) >= SEMANTIC_NEAR_MIN_COSINE,
            _ => true,
        };
        let is_exact = exact_b3
            || (both_informative
                && p_dist <= EXACT_HASH_MAX_DIST
                && d_dist <= EXACT_HASH_MAX_DIST
                && semantic_ok);
        let is_near = both_informative
            && p_dist <= PHASH_NEAR_MAX_DIST
            && d_dist <= DHASH_NEAR_MAX_DIST
            && semantic_ok;
        if is_exact || is_near {
            if is_exact {
                best_kind = "exact";
            }
            let sim = 1.0 - ((p_dist + d_dist) as f32 / 128.0);
            if sim > best_sim {
                best_sim = sim;
            }
            if existing_group.is_none() && peer.dup_group_id.is_some() {
                existing_group = peer.dup_group_id.clone();
            }
            matched_ids.push(peer.asset_id.clone());
        }
    }

    if matched_ids.len() == 1 {
        let primary_copies: i64 = tx
            .query_row(
                "SELECT COUNT(*) FROM file_instances
                 WHERE asset_id = ?1 AND role = 'primary' AND hash_state != 'missing'",
                [asset_id],
                |r| r.get(0),
            )
            .unwrap_or(1);
        if primary_copies >= 2 {
            let group_id = format!("exact-{}", &blake3::hash(asset_id.as_bytes()).to_hex()[..8]);
            tx.execute(
                "UPDATE analysis_media_fingerprints SET dup_group_id = ?1, dup_kind = 'exact', updated_at = ?2
                 WHERE asset_id = ?3",
                params![group_id, now, asset_id],
            )?;
            write_phash_signal(
                tx,
                asset_id,
                fp.phash_u64,
                fp.dhash_u64,
                true,
                Some(&group_id),
                Some("exact"),
                1.0,
                primary_copies as usize,
                true,
                now,
            )?;
            return Ok(());
        }
        write_phash_signal(
            tx,
            asset_id,
            fp.phash_u64,
            fp.dhash_u64,
            false,
            None,
            None,
            1.0,
            1,
            false,
            now,
        )?;
        return Ok(());
    }

    let group_id = existing_group.unwrap_or_else(|| {
        format!("dup-{}", &blake3::hash(asset_id.as_bytes()).to_hex()[..8])
    });

    let mut group_members: HashMap<String, PeerRow> = HashMap::new();
    for peer in peers {
        if matched_ids.contains(&peer.asset_id) || peer.dup_group_id.as_deref() == Some(&group_id) {
            group_members.insert(peer.asset_id.clone(), peer);
        }
    }

    let keep_id = group_members
        .values()
        .max_by(|a, b| a.rank_score().total_cmp(&b.rank_score()))
        .map(|m| m.asset_id.clone())
        .unwrap_or_else(|| asset_id.to_string());
    let group_size = group_members.len();

    for member in group_members.values() {
        let dup_kind = if member.dup_kind.as_deref() == Some("exact") || best_kind == "exact" {
            "exact"
        } else {
            "near"
        };
        tx.execute(
            "UPDATE analysis_media_fingerprints SET dup_group_id = ?1, dup_kind = ?2, updated_at = ?3
             WHERE asset_id = ?4",
            params![group_id, dup_kind, now, member.asset_id],
        )?;
        write_phash_signal(
            tx,
            &member.asset_id,
            member.phash_u64,
            member.dhash_u64,
            true,
            Some(&group_id),
            Some(dup_kind),
            best_sim.max(0.85),
            group_size,
            member.asset_id == keep_id,
            now,
        )?;
    }
    Ok(())
}

#[allow(clippy::too_many_arguments)]
fn write_phash_signal(
    tx: &Transaction<'_>,
    asset_id: &str,
    phash: u64,
    dhash: u64,
    is_duplicate: bool,
    group_id: Option<&str>,
    duplicate_kind: Option<&str>,
    similarity: f32,
    group_size: usize,
    recommended_keep: bool,
    now: &str,
) -> Result<()> {
    let summary = if is_duplicate {
        let kind_label = if duplicate_kind == Some("exact") {
            "完全重复"
        } else {
            "近似连拍"
        };
        format!(
            "重复组 #{} ({kind_label} · {group_size} 张)",
            group_id.unwrap_or("")
        )
    } else {
        "唯一画面".to_string()
    };
    let payload = json!({
        "phash_hex": format!("{phash:016x}"),
        "dhash_hex": format!("{dhash:016x}"),
        "is_duplicate": is_duplicate,
        "group_id": group_id,
        "duplicate_kind": duplicate_kind,
        "similarity": (similarity * 1000.0).round() / 1000.0,
        "group_size": group_size,
        "recommended_keep": recommended_keep,
        "keep_reason": if recommended_keep { Some("最高清晰度与分辨率") } else { None },
    });
    tx.execute(
        "INSERT OR REPLACE INTO asset_signals(
            signal_id, asset_id, signal_type, extractor_name, extractor_version,
            confidence, text_summary, payload_json, created_at, updated_at
         ) VALUES(?1, ?2, 'phash', 'potags_dedup', '1', ?3, ?4, ?5, ?6, ?6)",
        params![
            format!("signal-{asset_id}-phash"),
            asset_id,
            similarity.clamp(0.0, 1.0) as f64,
            summary,
            payload.to_string(),
            now,
        ],
    )?;
    Ok(())
}

struct PeerRow {
    asset_id: String,
    phash_u64: u64,
    dhash_u64: u64,
    sharpness_score: f32,
    aesthetic_score: f32,
    pixels: u64,
    blake3: Option<String>,
    dup_group_id: Option<String>,
    dup_kind: Option<String>,
    semantic_vec: Option<Vec<f32>>,
}

impl PeerRow {
    fn rank_score(&self) -> f64 {
        let mp = (self.pixels as f64 / 12_000_000.0).clamp(0.0, 2.0);
        let sharp = (self.sharpness_score as f64 / 200.0).clamp(0.0, 2.0);
        let aes = ((self.aesthetic_score as f64 + 1.0) * 0.5).clamp(0.0, 1.0);
        mp * 0.35 + sharp * 0.45 + aes * 0.20
    }
}

fn load_library_fingerprints(tx: &Transaction<'_>, library_id: &str) -> Result<Vec<PeerRow>> {
    let mut stmt = tx.prepare(
        "SELECT fp.asset_id, fp.phash_u64, fp.dhash_u64, fp.sharpness_score,
                COALESCE(fp.aesthetic_score, 0.0),
                COALESCE(a.width, 0) * COALESCE(a.height, 0),
                (SELECT fi.blake3_hash FROM file_instances fi
                 WHERE fi.asset_id = fp.asset_id AND fi.role = 'primary' LIMIT 1),
                fp.dup_group_id, fp.dup_kind,
                (SELECT v.vector_blob FROM analysis_semantic_vectors v
                 WHERE v.asset_id = fp.asset_id AND v.model_name = ?2 LIMIT 1)
         FROM analysis_media_fingerprints fp
         JOIN logical_assets a ON a.asset_id = fp.asset_id
         WHERE fp.library_id = ?1 AND a.is_deleted = 0 AND a.vault_state = 'none'",
    )?;
    let rows = stmt
        .query_map(params![library_id, crate::siglip2::SIGLIP2_MODEL_NAME], |r| {
            let blob: Option<Vec<u8>> = r.get(9)?;
            Ok(PeerRow {
                asset_id: r.get(0)?,
                phash_u64: r.get::<_, i64>(1)? as u64,
                dhash_u64: r.get::<_, i64>(2)? as u64,
                sharpness_score: r.get::<_, f64>(3)? as f32,
                aesthetic_score: r.get::<_, f64>(4)? as f32,
                pixels: r.get::<_, i64>(5)?.max(0) as u64,
                blake3: r.get(6)?,
                dup_group_id: r.get(7)?,
                dup_kind: r.get(8)?,
                semantic_vec: blob.map(|b| crate::siglip2::decode_f32_blob(&b)),
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn load_semantic_vec(tx: &Transaction<'_>, asset_id: &str) -> Result<Option<Vec<f32>>> {
    let blob: Option<Vec<u8>> = tx
        .query_row(
            "SELECT vector_blob FROM analysis_semantic_vectors
             WHERE asset_id = ?1 AND model_name = ?2 LIMIT 1",
            params![asset_id, crate::siglip2::SIGLIP2_MODEL_NAME],
            |r| r.get(0),
        )
        .optional()?;
    Ok(blob.map(|b| crate::siglip2::decode_f32_blob(&b)))
}

fn load_primary_blake3(tx: &Transaction<'_>, asset_id: &str) -> Result<Option<String>> {
    Ok(tx
        .query_row(
            "SELECT blake3_hash FROM file_instances
             WHERE asset_id = ?1 AND role = 'primary' AND blake3_hash IS NOT NULL LIMIT 1",
            [asset_id],
            |r| r.get(0),
        )
        .optional()?)
}
