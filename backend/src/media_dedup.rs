use crate::media_quality::MediaFingerprint;
use anyhow::Result;
use rusqlite::{params, OptionalExtension, Transaction};
use serde_json::json;
use std::{
    collections::{HashMap, HashSet},
    sync::{atomic::{AtomicU64, Ordering}, Arc, Mutex, OnceLock},
};

pub(crate) const PHASH_NEAR_MAX_DIST: u32 = 10;
const DHASH_NEAR_MAX_DIST: u32 = 12;
const SEMANTIC_NEAR_MIN_COSINE: f32 = 0.85;
static HASH_LRU_TICK: AtomicU64 = AtomicU64::new(1);

struct CachedHashIndex {
    visible_count: i64,
    max_updated_at: String,
    last_used: u64,
    entries: Arc<Vec<HashIndexEntry>>,
    by_asset: HashMap<String, usize>,
}

static HASH_INDEX_CACHE: OnceLock<Mutex<HashMap<String, CachedHashIndex>>> = OnceLock::new();

pub fn clear_hash_index_cache() {
    if let Some(cache) = HASH_INDEX_CACHE.get() {
        cache.lock().unwrap_or_else(|e| e.into_inner()).clear();
    }
}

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
    let primary = verified_primary(tx, asset_id)?;
    let exact_b3_ids: std::collections::HashSet<String> = match &primary {
        Some((hash, _)) => find_exact_blake3_matches(tx, library_id, asset_id, hash)?,
        None => std::collections::HashSet::new(),
    };
    let my_hash_informative = is_informative_hash(fp.phash_u64) && is_informative_hash(fp.dhash_u64);

    // Phase 1：全内存零分配位距离 + 索引哈希初筛（O(N) 整型位异或，无任何向量解码或子查询）
    struct MatchCand {
        asset_id: String,
        p_dist: u32,
        d_dist: u32,
        is_exact_b3: bool,
    }
    let mut cands = Vec::new();
    for entry in hash_index.iter() {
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
            });
        }
    }

    if cands.is_empty() {
        return persist_singleton_dup_state(tx, asset_id, fp, primary, now);
    }

    // Phase 2：仅对命中的极少数候选（以及同组现有成员）按需解码语义向量与质量排序字段
    let need_semantic = cands.iter().any(|c| !c.is_exact_b3);
    let my_vec = if need_semantic { load_semantic_vec(tx, asset_id)? } else { None };
    let mut detail_ids: std::collections::HashSet<String> = cands.iter().map(|c| c.asset_id.clone()).collect();
    detail_ids.insert(asset_id.to_string());
    let peers = load_peer_details(tx, library_id, &detail_ids, my_vec.is_some())?;

    let mut matched_ids = vec![asset_id.to_string()];
    let mut best_sim: f32 = 0.0;
    let mut existing_groups: HashSet<String> = HashSet::new();
    let mut existing_group: Option<String> = None;

    for c in &cands {
        // A cached candidate may have been deleted or moved to the vault.
        let Some(peer) = peers.get(&c.asset_id) else { continue };
        let semantic_ok = if !c.is_exact_b3 {
            match (&my_vec, peer.semantic_vec.as_ref()) {
                (Some(a), Some(b)) => crate::siglip2::dot_product(a, b) >= SEMANTIC_NEAR_MIN_COSINE,
                _ => true,
            }
        } else {
            true
        };
        // Even an identical pair of perceptual hashes only proves visual similarity.
        if semantic_ok {
            let sim = 1.0 - ((c.p_dist + c.d_dist) as f32 / 128.0);
            if sim > best_sim {
                best_sim = sim;
            }
            if let Some(ref gid) = peer.dup_group_id {
                existing_groups.insert(gid.clone());
                if existing_group.is_none() {
                    existing_group = Some(gid.clone());
                }
            }
            matched_ids.push(c.asset_id.clone());
        }
    }

    if matched_ids.len() == 1 {
        return persist_singleton_dup_state(tx, asset_id, fp, primary, now);
    }

    let group_id = existing_group.unwrap_or_else(|| {
        format!("dup-{}", &blake3::hash(asset_id.as_bytes()).to_hex()[..8])
    });
    existing_groups.insert(group_id.clone());

    // 传递合并：若当前图同时桥接了多个既存重复组，把全部涉及组的所有成员一并收拢到主组并统一择优
    let mut missing_group_ids = HashSet::new();
    for entry in hash_index.iter() {
        if entry
            .dup_group_id
            .as_deref()
            .is_some_and(|gid| existing_groups.contains(gid))
            && !peers.contains_key(&entry.asset_id)
        {
            missing_group_ids.insert(entry.asset_id.clone());
        }
    }
    let extra_peers = if missing_group_ids.is_empty() {
        HashMap::new()
    } else {
        load_peer_details(tx, library_id, &missing_group_ids, false)?
    };

    let matched_set: HashSet<&str> = matched_ids.iter().map(String::as_str).collect();
    let mut group_members: HashMap<String, PeerRow> = HashMap::new();
    for (_, peer) in peers.into_iter().chain(extra_peers.into_iter()) {
        let in_colliding_group = peer
            .dup_group_id
            .as_deref()
            .is_some_and(|gid| existing_groups.contains(gid));
        if matched_set.contains(peer.asset_id.as_str()) || in_colliding_group {
            group_members.insert(peer.asset_id.clone(), peer);
        }
    }

    let Some((keeper, reason)) = choose_keeper(&group_members) else { return Ok(()) };
    let group_size = group_members.len();
    // A bridge between two groups may be visual only. Never inherit/extrapolate
    // an older "exact" flag from a single pair to the whole connected component.
    let exact = primary.is_some() && group_members.keys()
        .all(|id| id == asset_id || exact_b3_ids.contains(id));
    let dup_kind = if exact { "exact" } else { "near" };

    for member in group_members.values() {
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
            if exact { 1.0 } else { best_sim },
            group_size,
            (member.asset_id == keeper.asset_id).then_some(reason),
            now,
        )?;
    }
    Ok(())
}

fn persist_singleton_dup_state(
    tx: &Transaction<'_>,
    asset_id: &str,
    fp: &MediaFingerprint,
    primary: Option<(String, usize)>,
    now: &str,
) -> Result<()> {
    let primary_copies = primary.map_or(0, |(_, count)| count);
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
            primary_copies,
            Some("主文件校验值一致，伴随文件请另行核对"),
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
        None,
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
    keep_reason: Option<&str>,
    now: &str,
) -> Result<()> {
    let summary = if is_duplicate {
        let kind_label = if duplicate_kind == Some("exact") {
            "主文件相同"
        } else {
            "相似画面"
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
        "recommended_keep": keep_reason.is_some(),
        "keep_reason": keep_reason,
        "match_basis": duplicate_kind.map(|kind| if kind == "exact" { "verified_primary_blake3" } else { "visual" }),
    });
    tx.execute(
        "INSERT OR REPLACE INTO asset_signals(
            signal_id, asset_id, signal_type, extractor_name, extractor_version,
            confidence, text_summary, payload_json, created_at, updated_at
         ) VALUES(?1, ?2, 'phash', 'potags_dedup', '2', ?3, ?4, ?5, ?6, ?6)",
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

#[derive(Clone)]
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
    exposure_score: f32,
    is_blurry: bool,
    semantic_vec: Option<Vec<f32>>,
}

impl PeerRow {
    fn rank_score(&self) -> f64 {
        let mp = (self.pixels as f64 / 12_000_000.0).clamp(0.0, 2.0);
        let sharp = (self.sharpness_score as f64 / 200.0).clamp(0.0, 2.0);
        let aes = ((self.aesthetic_score as f64 + 1.0) * 0.5).clamp(0.0, 1.0);
        // Exposure is a tie-breaker, not a veto for high-key or low-key work.
        let exposure = (self.exposure_score as f64).clamp(0.0, 1.0);
        mp * 0.30 + sharp * 0.45 + aes * 0.15 + exposure * 0.10
    }
}

fn choose_keeper(members: &HashMap<String, PeerRow>) -> Option<(&PeerRow, &'static str)> {
    let winner = members.values().max_by(|a, b| {
        b.is_blurry.cmp(&a.is_blurry)
            .then_with(|| a.rank_score().total_cmp(&b.rank_score()))
            .then_with(|| b.asset_id.cmp(&a.asset_id))
    })?;
    let mut peers = members.values().filter(|p| p.asset_id != winner.asset_id);
    let reason = if peers.clone().any(|p| p.is_blurry == winner.is_blurry && p.rank_score() == winner.rank_score()) {
        "综合评分并列，建议对比细节"
    } else if !winner.is_blurry && peers.clone().all(|p| p.is_blurry) {
        "其他画面可能失焦或曝光异常"
    } else if peers.clone().all(|p| p.sharpness_score < winner.sharpness_score) {
        "sharpest"
    } else if peers.clone().all(|p| p.pixels < winner.pixels) {
        "highest_resolution"
    } else if peers.all(|p| p.exposure_score < winner.exposure_score) {
        "曝光评分最高"
    } else {
        "highest_quality"
    };
    Some((winner, reason))
}

fn load_hash_index(tx: &Transaction<'_>, library_id: &str) -> Result<Arc<Vec<HashIndexEntry>>> {
    let db_file = tx.path().unwrap_or("");
    if db_file.is_empty() || db_file == ":memory:" {
        return Ok(Arc::new(load_hash_index_full(tx, library_id)?));
    }
    let cache_key = format!("{db_file}::{library_id}");
    let (visible_count, max_updated_at): (i64, String) = tx.query_row(
        "SELECT COUNT(*), COALESCE(MAX(fp.updated_at), '') FROM analysis_media_fingerprints fp
         JOIN logical_assets a ON a.asset_id = fp.asset_id
         WHERE fp.library_id = ?1 AND a.is_deleted = 0 AND a.vault_state = 'none'",
        [library_id],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let cache = HASH_INDEX_CACHE.get_or_init(|| Mutex::new(HashMap::new()));
    let mut guard = cache.lock().unwrap_or_else(|e| e.into_inner());
    let tick = HASH_LRU_TICK.fetch_add(1, Ordering::Relaxed);
    if let Some(existing) = guard.get_mut(&cache_key) {
        if existing.visible_count == visible_count && existing.max_updated_at == max_updated_at {
            existing.last_used = tick;
            return Ok(Arc::clone(&existing.entries));
        }
        let delta_rows = visible_count - existing.visible_count;
        if (0..=128).contains(&delta_rows)
            && !existing.max_updated_at.is_empty()
            && max_updated_at >= existing.max_updated_at
        {
            let mut stmt = tx.prepare_cached(
                "SELECT fp.asset_id, fp.phash_u64, fp.dhash_u64, fp.dup_group_id
                 FROM analysis_media_fingerprints fp JOIN logical_assets a ON a.asset_id = fp.asset_id
                 WHERE fp.library_id = ?1 AND a.is_deleted = 0 AND a.vault_state = 'none' AND fp.updated_at >= ?2",
            )?;
            let mut rows = stmt.query(params![library_id, existing.max_updated_at])?;
            let entries_mut = Arc::make_mut(&mut existing.entries);
            while let Some(r) = rows.next()? {
                let entry = HashIndexEntry {
                    asset_id: r.get(0)?,
                    phash_u64: r.get::<_, i64>(1)? as u64,
                    dhash_u64: r.get::<_, i64>(2)? as u64,
                    dup_group_id: r.get(3)?,
                };
                if let Some(&idx) = existing.by_asset.get(&entry.asset_id) {
                    entries_mut[idx] = entry;
                } else {
                    let idx = entries_mut.len();
                    existing.by_asset.insert(entry.asset_id.clone(), idx);
                    entries_mut.push(entry);
                }
            }
            if existing.entries.len() as i64 == visible_count {
                existing.visible_count = visible_count;
                existing.max_updated_at = max_updated_at;
                existing.last_used = tick;
                return Ok(Arc::clone(&existing.entries));
            }
        }
    }
    let entries = Arc::new(load_hash_index_full(tx, library_id)?);
    let by_asset = entries.iter().enumerate().map(|(i, e)| (e.asset_id.clone(), i)).collect();
    if guard.len() >= 4 && !guard.contains_key(&cache_key) {
        if let Some(oldest_key) = guard.iter().min_by_key(|(_, v)| v.last_used).map(|(k, _)| k.clone()) {
            guard.remove(&oldest_key);
        }
    }
    guard.insert(
        cache_key,
        CachedHashIndex { visible_count, max_updated_at, last_used: tick, entries: Arc::clone(&entries), by_asset },
    );
    Ok(entries)
}

fn load_hash_index_full(tx: &Transaction<'_>, library_id: &str) -> Result<Vec<HashIndexEntry>> {
    let mut stmt = tx.prepare_cached(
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
         WHERE fi.blake3_hash = ?1 AND fi.role = 'primary' AND fi.hash_state = 'verified'
           AND fi.asset_id != ?2
           AND NOT EXISTS (SELECT 1 FROM file_instances other
               WHERE other.asset_id = fi.asset_id AND other.role = 'primary'
                 AND (other.hash_state != 'verified' OR other.blake3_hash IS NOT ?1))
           AND fp.library_id = ?3 AND a.is_deleted = 0 AND a.vault_state = 'none'",
    )?;
    let set = stmt
        .query_map(params![blake3_hash, asset_id, library_id], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<std::collections::HashSet<_>>>()?;
    Ok(set)
}

fn load_peer_details(
    tx: &Transaction<'_>,
    library_id: &str,
    ids: &std::collections::HashSet<String>,
    include_semantic: bool,
) -> Result<HashMap<String, PeerRow>> {
    let mut map = HashMap::with_capacity(ids.len());
    let mut stmt = tx.prepare(
        "SELECT fp.asset_id, fp.phash_u64, fp.dhash_u64, fp.sharpness_score,
                COALESCE(fp.aesthetic_score, 0.0),
                COALESCE(a.width, 0) * COALESCE(a.height, 0),
                fp.dup_group_id, fp.exposure_score, fp.is_blurry
         FROM analysis_media_fingerprints fp
         JOIN logical_assets a ON a.asset_id = fp.asset_id
         WHERE fp.asset_id = ?1 AND fp.library_id = ?2 AND a.vault_state = 'none' AND a.is_deleted = 0 LIMIT 1",
    )?;
    for id in ids {
        if let Some(mut peer) = stmt
            .query_row(params![id, library_id], |r| {
                Ok(PeerRow {
                    asset_id: r.get(0)?,
                    phash_u64: r.get::<_, i64>(1)? as u64,
                    dhash_u64: r.get::<_, i64>(2)? as u64,
                    sharpness_score: r.get::<_, f64>(3)? as f32,
                    aesthetic_score: r.get::<_, f64>(4)? as f32,
                    pixels: r.get::<_, i64>(5)?.max(0) as u64,
                    dup_group_id: r.get(6)?,
                    exposure_score: r.get(7)?,
                    is_blurry: r.get(8)?,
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

// Verified primary bytes only; neither pending copies nor RAW/XMP/Live companions
// establish identity. Never expose the digest in the user-facing signal.
fn verified_primary(tx: &Transaction<'_>, asset_id: &str) -> Result<Option<(String, usize)>> {
    let proof = tx
        .query_row(
            "SELECT MIN(blake3_hash), COUNT(*) FROM file_instances
             WHERE asset_id = ?1 AND role = 'primary'
             HAVING COUNT(*) = COUNT(blake3_hash)
               AND MIN(hash_state = 'verified') = 1 AND MIN(blake3_hash) = MAX(blake3_hash)",
            [asset_id],
            |r| Ok((r.get::<_, String>(0)?, r.get(1)?)),
        )
        .optional()?;
    Ok(proof.filter(|(hash, _)| blake3::Hash::from_hex(hash).is_ok()))
}
