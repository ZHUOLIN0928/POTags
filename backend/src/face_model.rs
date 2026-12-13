use anyhow::Result;
use rusqlite::{params, Connection, OptionalExtension};
use std::collections::HashMap;

pub const MAX_SUB_PROTOTYPES: usize = 3;
pub const MIN_QUALITY_FOR_SEED: f32 = 0.42;
pub const MIN_QUALITY_FOR_SUB_PROTO: f32 = 0.48;
pub const MARGIN_MIN_GAP: f32 = 0.05;
pub const HARD_NEG_REJECT_SIM: f32 = 0.50;
pub const SOFT_NEG_PENALTY_FLOOR: f32 = 0.34;
pub const ROCCHIO_ALPHA: f32 = 0.14;

#[derive(Debug, Clone)]
pub struct PositiveSample {
    pub embedding: Vec<f32>,
    pub quality: f32,
    pub user_confirmed: bool,
}

#[derive(Debug, Clone)]
pub struct IdentityModel {
    pub identity_id: String,
    pub main_proto: Vec<f32>,
    pub sub_protos: Vec<Vec<f32>>,
    pub neg_protos: Vec<Vec<f32>>,
    pub adaptive_threshold: Option<f32>,
    pub sample_count: i64,
    pub user_labeled: bool,
}

#[derive(Debug, Clone)]
pub struct BuiltIdentityModel {
    pub main_proto: Vec<f32>,
    pub sub_protos: Vec<Vec<f32>>,
    pub adaptive_threshold: Option<f32>,
    pub negative_count: i64,
}

#[derive(Debug, Clone, Copy)]
pub struct MatchDecision {
    pub score: f32,
    pub main_sim: f32,
    pub eff_threshold: f32,
}

pub fn encode_vec_blob(vec: &[f32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(vec.len() * 4);
    for &v in vec {
        out.extend_from_slice(&v.to_le_bytes());
    }
    out
}

pub fn decode_vec_blob(blob: &[u8]) -> Option<Vec<f32>> {
    if blob.is_empty() || blob.len() % 4 != 0 {
        return None;
    }
    let mut out = Vec::with_capacity(blob.len() / 4);
    for chunk in blob.chunks_exact(4) {
        out.push(f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]));
    }
    Some(out)
}

pub fn decode_embedding_fallback(blob: Option<&[u8]>, json_str: &str) -> Option<Vec<f32>> {
    if let Some(b) = blob {
        if let Some(v) = decode_vec_blob(b) {
            return Some(v);
        }
    }
    serde_json::from_str::<Vec<f32>>(json_str).ok().filter(|v| !v.is_empty())
}

pub fn encode_sub_protos(protos: &[Vec<f32>]) -> Option<Vec<u8>> {
    let dim = protos.first()?.len();
    if dim == 0 {
        return None;
    }
    let mut out = Vec::with_capacity(4 + protos.len() * dim * 4);
    out.extend_from_slice(&(dim as u32).to_le_bytes());
    for proto in protos {
        if proto.len() != dim {
            continue;
        }
        for &v in proto {
            out.extend_from_slice(&v.to_le_bytes());
        }
    }
    Some(out)
}

pub fn decode_sub_protos(blob: Option<&[u8]>) -> Vec<Vec<f32>> {
    let Some(bytes) = blob else {
        return Vec::new();
    };
    if bytes.len() < 8 {
        return Vec::new();
    }
    let dim = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize;
    if dim == 0 || (bytes.len() - 4) % (dim * 4) != 0 {
        return Vec::new();
    }
    let count = (bytes.len() - 4) / (dim * 4);
    let mut out = Vec::with_capacity(count);
    for idx in 0..count {
        let start = 4 + idx * dim * 4;
        if let Some(vec) = decode_vec_blob(&bytes[start..start + dim * 4]) {
            out.push(vec);
        }
    }
    out
}

pub fn dot_normalized(a: &[f32], b: &[f32]) -> Option<f32> {
    if a.is_empty() || a.len() != b.len() {
        return None;
    }
    let mut sum = 0.0f32;
    let mut na = 0.0f32;
    let mut nb = 0.0f32;
    for (&x, &y) in a.iter().zip(b) {
        sum += x * y;
        na += x * x;
        nb += y * y;
    }
    let denom = na.sqrt() * nb.sqrt();
    (denom > f32::EPSILON && denom.is_finite()).then_some((sum / denom).clamp(-1.0, 1.0))
}

pub fn normalize_in_place(vec: &mut [f32]) {
    let norm = vec.iter().map(|v| v * v).sum::<f32>().sqrt();
    if norm > f32::EPSILON && norm.is_finite() {
        for v in vec {
            *v /= norm;
        }
    }
}

/// 根据高质量正样本与已记录负样本，计算质量加权质心、Rocchio 负样本推离、多样子原型与自适应阈值。
pub fn build_identity_model(
    positives: &[PositiveSample],
    negatives: &[Vec<f32>],
    base_threshold: f32,
) -> Option<BuiltIdentityModel> {
    let dim = positives.first()?.embedding.len();
    if dim == 0 {
        return None;
    }

    // 先构造核心锚点（优先已确认或高质量人脸），再剔除/降权明显离群误入样本，防止质心漂移
    let has_confirmed = positives.iter().any(|s| s.user_confirmed && s.embedding.len() == dim);
    let has_hi_q = positives.iter().any(|s| s.quality >= 0.45 && s.embedding.len() == dim);
    let mut anchor = vec![0.0f32; dim];
    for s in positives {
        if s.embedding.len() != dim
            || (has_confirmed && !s.user_confirmed)
            || (!has_confirmed && has_hi_q && s.quality < 0.45)
        {
            continue;
        }
        let aw = (0.30 + 0.70 * s.quality.clamp(0.15, 1.0)) * if s.user_confirmed { 1.6 } else { 1.0 };
        for (acc, &v) in anchor.iter_mut().zip(&s.embedding) {
            *acc += v * aw;
        }
    }
    normalize_in_place(&mut anchor);
    let use_consistency = positives.len() >= 4 && anchor.iter().any(|&x| x.abs() > 1e-6);

    let mut weighted = vec![0.0f32; dim];
    let mut total_w = 0.0f32;
    for sample in positives {
        if sample.embedding.len() != dim {
            continue;
        }
        let q = sample.quality.clamp(0.15, 1.0);
        let confirm_boost = if sample.user_confirmed { 1.6 } else { 1.0 };
        let core_factor = if use_consistency && !sample.user_confirmed {
            let sim = dot_normalized(&sample.embedding, &anchor).unwrap_or(0.0);
            if sim < 0.34 { 0.0 } else if sim < 0.50 { 0.25 + 0.75 * ((sim - 0.34) / 0.16) } else { 1.0 }
        } else {
            1.0
        };
        let w = (0.30 + 0.70 * q) * confirm_boost * core_factor;
        if w <= 0.0 {
            continue;
        }
        for (acc, &v) in weighted.iter_mut().zip(&sample.embedding) {
            *acc += v * w;
        }
        total_w += w;
    }
    if total_w <= f32::EPSILON {
        return None;
    }
    normalize_in_place(&mut weighted);
    let raw_pos_mean = weighted.clone();

    // Rocchio 难负样本边界推离：只对靠近边界的负样本做温和推离，且限制偏角避免破坏正样本聚合。
    let mut hard_neg_sum = vec![0.0f32; dim];
    let mut hard_neg_w = 0.0f32;
    let mut max_neg_sim = 0.0f32;
    for neg in negatives {
        if neg.len() != dim {
            continue;
        }
        if let Some(sim) = dot_normalized(&raw_pos_mean, neg) {
            max_neg_sim = max_neg_sim.max(sim);
            if sim >= 0.25 {
                let weight = (sim - 0.20).clamp(0.05, 0.80);
                for (acc, &v) in hard_neg_sum.iter_mut().zip(neg) {
                    *acc += v * weight;
                }
                hard_neg_w += weight;
            }
        }
    }
    if hard_neg_w > f32::EPSILON {
        normalize_in_place(&mut hard_neg_sum);
        let mut pushed = raw_pos_mean.clone();
        for (p, &n) in pushed.iter_mut().zip(&hard_neg_sum) {
            *p -= ROCCHIO_ALPHA * n;
        }
        normalize_in_place(&mut pushed);
        // 安全护栏：推离后主原型必须与纯正均值保持 >= 0.94 余弦相似度
        if dot_normalized(&pushed, &raw_pos_mean).unwrap_or(0.0) >= 0.94 {
            weighted = pushed;
        }
    }

    // 挑选最多 K=3 个高质量且与主质心一致的多样核心子原型（核心球内最远点采样，防链式漂移）
    let mut candidates: Vec<&PositiveSample> = positives
        .iter()
        .filter(|s| {
            s.embedding.len() == dim
                && (s.quality >= MIN_QUALITY_FOR_SUB_PROTO || s.user_confirmed)
                && dot_normalized(&s.embedding, &weighted).unwrap_or(0.0)
                    >= if s.user_confirmed { 0.42 } else { 0.48 }
        })
        .collect();
    candidates.sort_by(|a, b| {
        let wa = a.quality + if a.user_confirmed { 0.35 } else { 0.0 };
        let wb = b.quality + if b.user_confirmed { 0.35 } else { 0.0 };
        wb.total_cmp(&wa)
    });

    let mut sub_protos: Vec<Vec<f32>> = Vec::with_capacity(MAX_SUB_PROTOTYPES);
    if let Some(best) = candidates.first() {
        sub_protos.push(best.embedding.clone());
    }
    while sub_protos.len() < MAX_SUB_PROTOTYPES && candidates.len() > sub_protos.len() {
        let mut best_pick: Option<(&PositiveSample, f32)> = None;
        for cand in &candidates {
            let max_sim_to_picked = sub_protos
                .iter()
                .filter_map(|p| dot_normalized(&cand.embedding, p))
                .fold(0.0f32, f32::max);
            if max_sim_to_picked > 0.88 {
                continue;
            }
            let diversity = 1.0 - max_sim_to_picked;
            if best_pick.map(|(_, d)| diversity > d).unwrap_or(true) {
                best_pick = Some((*cand, diversity));
            }
        }
        if let Some((pick, _)) = best_pick {
            sub_protos.push(pick.embedding.clone());
        } else {
            break;
        }
    }

    // 自适应阈值：存在负样本时适度收紧边界，但封顶在 0.64 防止单张遮挡误否决导致该人物后续照片大面积碎片化。
    let adaptive_threshold = if !negatives.is_empty() && max_neg_sim > 0.25 {
        let tightened = base_threshold.max(max_neg_sim + 0.05).clamp(0.42, 0.64);
        Some(tightened)
    } else {
        None
    };

    Some(BuiltIdentityModel {
        main_proto: weighted,
        sub_protos,
        adaptive_threshold,
        negative_count: negatives.len() as i64,
    })
}

/// 计算单张人脸与某个人物模型的综合匹配分（含多子原型一致性检验 + 负原型硬/软排斥 + 质量自适应门槛）。
pub fn score_face_against_identity(
    face_emb: &[f32],
    face_quality: f32,
    model: &IdentityModel,
    base_threshold: f32,
) -> Option<MatchDecision> {
    let main_sim = dot_normalized(face_emb, &model.main_proto)?;
    let (sub_max, sub_avg) = if model.sub_protos.is_empty() {
        (main_sim, main_sim)
    } else {
        let mut mx = f32::NEG_INFINITY;
        let mut sum = 0.0f32;
        let mut cnt = 0usize;
        for sub in &model.sub_protos {
            if let Some(s) = dot_normalized(face_emb, sub) {
                mx = mx.max(s);
                sum += s;
                cnt += 1;
            }
        }
        if mx.is_finite() && cnt > 0 {
            (mx, sum / cnt as f32)
        } else {
            (main_sim, main_sim)
        }
    };

    let mut score = 0.65 * main_sim + 0.35 * sub_max;

    // 负原型排斥检查：对已移除/否决的错误人脸及其近邻实施硬拦截与软惩罚
    let max_neg_sim = model
        .neg_protos
        .iter()
        .filter_map(|neg| dot_normalized(face_emb, neg))
        .fold(f32::NEG_INFINITY, f32::max);

    if max_neg_sim.is_finite() {
        // 相对胜出优势保护：高正样本分（如 0.80 远超负样本 0.51）不被误杀，仅在接近负样本或优势不足时硬拒绝
        if max_neg_sim >= score - 0.04 || (max_neg_sim >= HARD_NEG_REJECT_SIM && score < max_neg_sim + 0.14) {
            return None;
        }
        if max_neg_sim > SOFT_NEG_PENALTY_FLOOR {
            score -= (max_neg_sim - SOFT_NEG_PENALTY_FLOOR) * 0.48;
        }
    }

    // 质量越低的模糊/侧脸，自动并入的门槛越高，杜绝垃圾脸搭桥串人
    let quality_penalty = if face_quality < MIN_QUALITY_FOR_SEED {
        ((MIN_QUALITY_FOR_SEED - face_quality) * 0.25).clamp(0.03, 0.12)
    } else {
        0.0
    };
    let eff_threshold = model
        .adaptive_threshold
        .unwrap_or(base_threshold)
        .max(base_threshold * 0.92)
        + quality_penalty;

    // 一致性门控：大簇更看重主质心（防子原型滚雪球漂移），子原型用均值代替单一极端最小值的误伤
    let max_main_lag = if !model.user_labeled && model.sample_count >= 5 { 0.04 } else { 0.07 };
    if main_sim < eff_threshold - max_main_lag || sub_avg < eff_threshold - 0.14 {
        return None;
    }

    Some(MatchDecision {
        score,
        main_sim,
        eff_threshold,
    })
}

/// 选出最佳人物归属（内置 Top1-Top2 Margin 保护，模糊两可时拒绝强行归并）。
pub fn select_best_identity<'a>(
    face_emb: &[f32],
    face_quality: f32,
    candidates: &'a [IdentityModel],
    base_threshold: f32,
) -> Option<&'a IdentityModel> {
    let mut best: Option<(&'a IdentityModel, MatchDecision)> = None;
    let mut second_score = f32::NEG_INFINITY;

    for model in candidates {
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
    // Margin 间隔保护：若第二候选人也很接近且不是高置信压倒优势，宁可拆出待确认，绝不误合并
    if second_score.is_finite()
        && second_score >= base_threshold - 0.06
        && (dec.score - second_score) < MARGIN_MIN_GAP
    {
        return None;
    }
    Some(winner)
}

/// 加载库内人物模型（含二进制向量、子原型与负原型集合，自动排除同图已出现与显式拒识的人物）。
pub fn load_candidate_models(
    conn: &Connection,
    library_id: &str,
    asset_id: &str,
    ordinal: i64,
) -> Result<Vec<IdentityModel>> {
    let mut neg_by_id: HashMap<String, Vec<Vec<f32>>> = HashMap::new();
    {
        let mut neg_stmt = conn.prepare(
            "SELECT r.rejected_identity_id, r.embedding_blob, o.embedding_blob, o.embedding_json
             FROM analysis_face_rejections r
             JOIN analysis_face_identities i ON i.identity_id = r.rejected_identity_id
             LEFT JOIN analysis_face_observations o
               ON o.asset_id = r.asset_id AND o.face_ordinal = r.face_ordinal
             WHERE i.library_id = ?1",
        )?;
        let rows = neg_stmt.query_map([library_id], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, Option<Vec<u8>>>(1)?,
                row.get::<_, Option<Vec<u8>>>(2)?,
                row.get::<_, Option<String>>(3)?,
            ))
        })?;
        for row in rows {
            let (id, rej_blob, obs_blob, obs_json) = row?;
            let vec = rej_blob
                .as_deref()
                .and_then(decode_vec_blob)
                .or_else(|| obs_blob.as_deref().and_then(decode_vec_blob))
                .or_else(|| obs_json.as_deref().and_then(|s| serde_json::from_str::<Vec<f32>>(s).ok()));
            if let Some(v) = vec {
                neg_by_id.entry(id).or_default().push(v);
            }
        }
    }

    let mut stmt = conn.prepare(
        "SELECT i.identity_id, i.embedding_blob, i.embedding_json, i.sub_prototypes_blob,
                i.adaptive_threshold, i.sample_count, COALESCE(i.user_labeled, 0)
         FROM analysis_face_identities i
         WHERE i.library_id = ?1
           AND NOT EXISTS (
               SELECT 1 FROM analysis_face_rejections r
               WHERE r.asset_id = ?2 AND r.face_ordinal = ?3 AND r.rejected_identity_id = i.identity_id
           )
           AND NOT EXISTS (
               SELECT 1 FROM analysis_face_observations co
               WHERE co.asset_id = ?2 AND co.face_ordinal != ?3 AND co.identity_id = i.identity_id
           )",
    )?;
    let rows = stmt.query_map(params![library_id, asset_id, ordinal], |row| {
        Ok((
            row.get::<_, String>(0)?,
            row.get::<_, Option<Vec<u8>>>(1)?,
            row.get::<_, String>(2)?,
            row.get::<_, Option<Vec<u8>>>(3)?,
            row.get::<_, Option<f32>>(4)?,
            row.get::<_, i64>(5)?,
            row.get::<_, i64>(6)?,
        ))
    })?;

    let mut models = Vec::new();
    for row in rows {
        let (identity_id, emb_blob, emb_json, sub_blob, adaptive_threshold, sample_count, labeled) = row?;
        let Some(main_proto) = decode_embedding_fallback(emb_blob.as_deref(), &emb_json) else {
            continue;
        };
        let sub_protos = decode_sub_protos(sub_blob.as_deref());
        let neg_protos = neg_by_id.remove(&identity_id).unwrap_or_default();
        models.push(IdentityModel {
            identity_id,
            main_proto,
            sub_protos,
            neg_protos,
            adaptive_threshold,
            sample_count,
            user_labeled: labeled != 0,
        });
    }
    Ok(models)
}

/// 加载单个人物模型（含负原型），供审阅候选打分与二阶凝聚复用。
pub fn load_single_identity_model(conn: &Connection, identity_id: &str) -> Result<Option<IdentityModel>> {
    let row = conn
        .query_row(
            "SELECT embedding_blob, embedding_json, sub_prototypes_blob, adaptive_threshold, sample_count, COALESCE(user_labeled, 0)
             FROM analysis_face_identities WHERE identity_id = ?1",
            [identity_id],
            |r| {
                Ok((
                    r.get::<_, Option<Vec<u8>>>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, Option<Vec<u8>>>(2)?,
                    r.get::<_, Option<f32>>(3)?,
                    r.get::<_, i64>(4)?,
                    r.get::<_, i64>(5)?,
                ))
            },
        )
        .optional()?;
    let Some((emb_blob, emb_json, sub_blob, adaptive_threshold, sample_count, labeled)) = row else {
        return Ok(None);
    };
    let Some(main_proto) = decode_embedding_fallback(emb_blob.as_deref(), &emb_json) else {
        return Ok(None);
    };

    let mut neg_protos = Vec::new();
    let mut neg_stmt = conn.prepare(
        "SELECT r.embedding_blob, o.embedding_blob, o.embedding_json
         FROM analysis_face_rejections r
         LEFT JOIN analysis_face_observations o
           ON o.asset_id = r.asset_id AND o.face_ordinal = r.face_ordinal
         WHERE r.rejected_identity_id = ?1",
    )?;
    let neg_rows = neg_stmt.query_map([identity_id], |r| {
        Ok((
            r.get::<_, Option<Vec<u8>>>(0)?,
            r.get::<_, Option<Vec<u8>>>(1)?,
            r.get::<_, Option<String>>(2)?,
        ))
    })?;
    for nr in neg_rows {
        let (rb, ob, oj) = nr?;
        if let Some(v) = rb
            .as_deref()
            .and_then(decode_vec_blob)
            .or_else(|| ob.as_deref().and_then(decode_vec_blob))
            .or_else(|| oj.as_deref().and_then(|s| serde_json::from_str::<Vec<f32>>(s).ok()))
        {
            neg_protos.push(v);
        }
    }

    Ok(Some(IdentityModel {
        identity_id: identity_id.to_string(),
        main_proto,
        sub_protos: decode_sub_protos(sub_blob.as_deref()),
        neg_protos,
        adaptive_threshold,
        sample_count,
        user_labeled: labeled != 0,
    }))
}
