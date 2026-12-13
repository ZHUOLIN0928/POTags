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
    let hash_index = load_hash_index(tx, library_id)?;
    let my_b3 = load_primary_blake3(tx, asset_id)?;
    let exact_b3_ids: std::collections::HashSet<String> = match my_b3.as_deref() {
        Some(hash) => find_exact_blake3_matches(tx, library_id, asset_id, hash)?,
        None => std::collections::HashSet::new(),
    };
    let my_hash_informative = is_informative_hash(fp.phash_u64) && is_informative_hash(fp.dhash_u64);

    // Phase 1：全内存零分配位距离 + 索引哈希初筛（O(N) 整型位异或，无任何向量解码或子查询）
    struct MatchCand {
        asset_id: String,
        p_dist: u32,
        d_dist: u32,
        is_exact_b3: bool,
        both_informative: bool,
        dup_group_id: Option<String>,
    }
    let mut cands = Vec::new();
    for entry in &hash_index {
        if entry.asset_id == asset_id {
            continue;
        }
        let is_exact_b3 = exact_b3_ids.contains(&entry.asset_id);
        let p_dist = (fp.phash_u64 ^ entry.phash_u64).count_ones();
        let d_dist = (fp.dhash_u64 ^ entry.dhash_u64).count_ones();
        let both_informative = my_hash_informative
            && is_informative_hash(entry.phash_u64)
            && is_informative_hash(entry.dhash_u64);
        let hash_match = both_informative && p_dist <= PHASH_NEAR_MAX_DIST && d_dist <= DHASH_NEAR_MAX_DIST;
        if is_exact_b3 || hash_match {
            cands.push(MatchCand {
                asset_id: entry.asset_id.clone(),
                p_dist,
                d_dist,
                is_exact_b3,
                both_informative,
                dup_group_id: entry.dup_group_id.clone(),
            });
        }
    }

    if cands.is_empty() {
        return persist_singleton_dup_state(tx, asset_id, fp, now);
    }

    // Phase 2：仅对命中的极少数候选（以及同组现有成员）按需解码语义向量与质量排序字段
    let need_semantic = cands.iter().any(|c| !c.is_exact_b3);
    let my_vec = if need_semantic { load_semantic_vec(tx, asset_id)? } else { None };
    let mut detail_ids: std::collections::HashSet<String> = cands.iter().map(|c| c.asset_id.clone()).collect();
    detail_ids.insert(asset_id.to_string());
    let peers = load_peer_details(tx, &detail_ids, my_vec.is_some())?;

    let mut matched_ids = vec![asset_id.to_string()];
    let mut best_kind = "near";
    let mut best_sim: f32 = 0.0;
    let mut existing_group: Option<String> = None;

    for c in &cands {
        let semantic_ok = if !c.is_exact_b3 {
            match (&my_vec, peers.get(&c.asset_id).and_then(|p| p.semantic_vec.as_ref())) {
                (Some(a), Some(b)) => crate::siglip2::dot_product(a, b) >= SEMANTIC_NEAR_MIN_COSINE,
                _ => true,
            }
        } else {
            true
        };
        let is_exact = c.is_exact_b3
            || (c.both_informative
                && c.p_dist <= EXACT_HASH_MAX_DIST
                && c.d_dist <= EXACT_HASH_MAX_DIST
                && semantic_ok);
        let is_near = c.both_informative && semantic_ok;
        if is_exact || is_near {
            if is_exact {
                best_kind = "exact";
            }
            let sim = 1.0 - ((c.p_dist + c.d_dist) as f32 / 128.0);
            if sim > best_sim {
                best_sim = sim;
            }
            if existing_group.is_none() && c.dup_group_id.is_some() {
                existing_group = c.dup_group_id.clone();
            }
            matched_ids.push(c.asset_id.clone());
        }
    }

    if matched_ids.len() == 1 {
        return persist_singleton_dup_state(tx, asset_id, fp, now);
    }

    let group_id = existing_group.unwrap_or_else(|| {
        format!("dup-{}", &blake3::hash(asset_id.as_bytes()).to_hex()[..8])
    });

    // 若既存分组还包含其他未直连成员，一并补查详情保持组内统一择优
    let mut missing_group_ids = std::collections::HashSet::new();
    for entry in &hash_index {
        if entry.dup_group_id.as_deref() == Some(group_id.as_str()) && !peers.contains_key(&entry.asset_id) {
            missing_group_ids.insert(entry.asset_id.clone());
        }
    }
    let extra_peers = if missing_group_ids.is_empty() {
        HashMap::new()
    } else {
        load_peer_details(tx, &missing_group_ids, false)?
    };

    let mut group_members: HashMap<String, PeerRow> = HashMap::new();
    for (_, peer) in peers.into_iter().chain(extra_peers.into_iter()) {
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

fn persist_singleton_dup_state(
    tx: &Transaction<'_>,
    asset_id: &str,
    fp: &MediaFingerprint,
    now: &str,
) -> Result<()> {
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
        return write_phash_signal(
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
        );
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
    )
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

struct HashIndexEntry {
    asset_id: String,
    phash_u64: u64,
    dhash_u64: u64,
    dup_group_id: Option<String>,
}

struct PeerRow {
    asset_id: String,
    phash_u64: u64,
    dhash_u64: u64,
    sharpness_score: f32,
    aesthetic_score: f32,
    pixels: u64,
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

fn load_hash_index(tx: &Transaction<'_>, library_id: &str) -> Result<Vec<HashIndexEntry>> {
    let mut stmt = tx.prepare(
        "SELECT fp.asset_id, fp.phash_u64, fp.dhash_u64, fp.dup_group_id
         FROM analysis_media_fingerprints fp
         JOIN logical_assets a ON a.asset_id = fp.asset_id
         WHERE fp.library_id = ?1 AND a.is_deleted = 0 AND a.vault_state = 'none'",
    )?;
    let rows = stmt
        .query_map([library_id], |r| {
            Ok(HashIndexEntry {
                asset_id: r.get(0)?,
                phash_u64: r.get::<_, i64>(1)? as u64,
                dhash_u64: r.get::<_, i64>(2)? as u64,
                dup_group_id: r.get(3)?,
            })
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

fn find_exact_blake3_matches(
    tx: &Transaction<'_>,
    library_id: &str,
    asset_id: &str,
    blake3_hash: &str,
) -> Result<std::collections::HashSet<String>> {
    let mut stmt = tx.prepare(
        "SELECT DISTINCT fi.asset_id
         FROM file_instances fi
         JOIN analysis_media_fingerprints fp ON fp.asset_id = fi.asset_id
         JOIN logical_assets a ON a.asset_id = fi.asset_id
         WHERE fi.blake3_hash = ?1 AND fi.role = 'primary' AND fi.asset_id != ?2
           AND fp.library_id = ?3 AND a.is_deleted = 0 AND a.vault_state = 'none'",
    )?;
    let set = stmt
        .query_map(params![blake3_hash, asset_id, library_id], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<std::collections::HashSet<_>>>()?;
    Ok(set)
}

fn load_peer_details(
    tx: &Transaction<'_>,
    ids: &std::collections::HashSet<String>,
    include_semantic: bool,
) -> Result<HashMap<String, PeerRow>> {
    let mut map = HashMap::with_capacity(ids.len());
    let mut stmt = tx.prepare(
        "SELECT fp.asset_id, fp.phash_u64, fp.dhash_u64, fp.sharpness_score,
                COALESCE(fp.aesthetic_score, 0.0),
                COALESCE(a.width, 0) * COALESCE(a.height, 0),
                fp.dup_group_id, fp.dup_kind
         FROM analysis_media_fingerprints fp
         JOIN logical_assets a ON a.asset_id = fp.asset_id
         WHERE fp.asset_id = ?1 LIMIT 1",
    )?;
    for id in ids {
        if let Some(mut peer) = stmt
            .query_row([id], |r| {
                Ok(PeerRow {
                    asset_id: r.get(0)?,
                    phash_u64: r.get::<_, i64>(1)? as u64,
                    dhash_u64: r.get::<_, i64>(2)? as u64,
                    sharpness_score: r.get::<_, f64>(3)? as f32,
                    aesthetic_score: r.get::<_, f64>(4)? as f32,
                    pixels: r.get::<_, i64>(5)?.max(0) as u64,
                    dup_group_id: r.get(6)?,
                    dup_kind: r.get(7)?,
                    semantic_vec: None,
                })
            })
            .optional()?
        {
            if include_semantic {
                peer.semantic_vec = load_semantic_vec(tx, &peer.asset_id)?;
            }
            map.insert(id.clone(), peer);
        }
    }
    Ok(map)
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
