use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum QueryIntent {
    /// 精确文件名/编号/扩展名（如 IMG_4829.JPG、DSC01234）
    ExactFilename,
    /// 结构化元信息（相机型号、年份/日期、媒体格式等）
    StructuredMeta,
    /// 开放自然语言视觉描述（如“海边日落逆光剪影”“蓝色天空下的猫”）
    NaturalSemantic,
    /// 通用短词（可能是人名、地点、标签或视觉概念）
    General,
}

impl QueryIntent {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::ExactFilename => "exact_filename",
            Self::StructuredMeta => "structured_meta",
            Self::NaturalSemantic => "natural_semantic",
            Self::General => "general",
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct DynamicWeights {
    pub exact_meta: f32,
    pub person: f32,
    pub fts: f32,
    pub user_tag: f32,
    pub personal_proto: f32,
    pub semantic: f32,
    pub fuzzy: f32,
}

pub fn weights_for_intent(intent: QueryIntent) -> DynamicWeights {
    match intent {
        QueryIntent::ExactFilename => DynamicWeights {
            exact_meta: 1.45,
            person: 0.90,
            fts: 1.10,
            user_tag: 0.95,
            personal_proto: 0.35,
            semantic: 0.22,
            fuzzy: 0.65,
        },
        QueryIntent::StructuredMeta => DynamicWeights {
            exact_meta: 1.30,
            person: 1.15,
            fts: 1.05,
            user_tag: 1.10,
            personal_proto: 0.70,
            semantic: 0.45,
            fuzzy: 0.55,
        },
        QueryIntent::NaturalSemantic => DynamicWeights {
            exact_meta: 0.95,
            person: 1.10,
            fts: 0.90,
            user_tag: 1.15,
            personal_proto: 1.20,
            semantic: 1.15,
            fuzzy: 0.40,
        },
        QueryIntent::General => DynamicWeights {
            exact_meta: 1.25,
            person: 1.25,
            fts: 1.05,
            user_tag: 1.20,
            personal_proto: 1.05,
            semantic: 0.85,
            fuzzy: 0.50,
        },
    }
}

pub fn classify_query_intent(query: &str) -> QueryIntent {
    let q = query.trim();
    let low = q.to_ascii_lowercase();
    if low.is_empty() {
        return QueryIntent::General;
    }
    let has_ext = [
        ".jpg", ".jpeg", ".heic", ".png", ".dng", ".raw", ".cr3", ".arw", ".nef", ".raf", ".mov",
        ".mp4", ".webp",
    ]
    .iter()
    .any(|ext| low.ends_with(ext));
    let looks_like_cam_file = low.starts_with("img_")
        || low.starts_with("dsc")
        || low.starts_with("dji_")
        || low.starts_with("pxl_")
        || low.starts_with("mvimg_")
        || low.starts_with("vid_");
    if has_ext || looks_like_cam_file {
        return QueryIntent::ExactFilename;
    }

    let is_year_or_date = (low.len() == 4 && low.chars().all(|c| c.is_ascii_digit()) && (low.starts_with("19") || low.starts_with("20")))
        || (low.contains("202") && (low.contains('-') || low.contains('/') || low.contains('年')));
    let is_camera_hint = [
        "iphone", "sony", "canon", "nikon", "fuji", "fujifilm", "leica", "dji", "hasselblad",
        "lumix", "ricoh", "gopro", "a7", "r5", "r6", "pro raw", "proraw",
    ]
    .iter()
    .any(|kw| low.contains(kw));
    if is_year_or_date || is_camera_hint {
        return QueryIntent::StructuredMeta;
    }

    let char_count = q.chars().count();
    let word_count = q.split_whitespace().count();
    let has_cjk = q.chars().any(|c| ('\u{4E00}'..='\u{9FFF}').contains(&c));
    if (has_cjk && char_count >= 5) || word_count >= 3 {
        return QueryIntent::NaturalSemantic;
    }
    QueryIntent::General
}

/// 安全的中文/多语言 FTS5 查询构造：去除会截断“里约/到达/存在”等实词的粗暴 `trim_matches`，
/// 仅剥离常见长口语虚词并生成精准分词子句。
pub fn build_safe_fts_query(query: &str) -> Option<String> {
    let mut cleaned = query.trim().to_string();
    for filler in [
        "拍摄的照片",
        "拍的照片",
        "拍的图片",
        "拍的视频",
        "拍摄的",
        "拍的",
        "的照片",
        "的图片",
        "的视频",
    ] {
        if cleaned.len() > filler.len() {
            cleaned = cleaned.replace(filler, " ");
        }
    }
    // 把句中连接虚词（仅在其前后都有实词时）替换为空格，不破坏词头/词尾实词
    let protected = ["里约", "到达", "存在", "所在", "过去", "下去", "回来", "里面", "那里", "这里"];
    let mut parts = Vec::new();
    for raw in cleaned.split(|c: char| {
        c.is_whitespace() || matches!(c, ',' | '，' | '、' | '+' | '/' | ';' | '；' | '|')
    }) {
        let mut token = raw.trim().to_string();
        if token.is_empty() {
            continue;
        }
        let is_protected = protected.iter().any(|p| token.contains(p));
        if !is_protected && token.chars().count() >= 3 {
            if token.starts_with('在') || token.starts_with('去') {
                token = token.chars().skip(1).collect();
            }
            if token.ends_with('的') && token.chars().count() >= 3 {
                token.pop();
            }
        }
        let tokenized = crate::text_index::tokenize(&token);
        let words: Vec<&str> = tokenized
            .split(|c: char| !c.is_alphanumeric())
            .filter(|w| !w.is_empty())
            .collect();
        if words.is_empty() {
            continue;
        }
        let phrase = format!("\"{}\"*", words.join(" "));
        let escaped = token.replace('\0', "").replace('"', "\"\"");
        if words.len() == 1 && words[0] == escaped {
            parts.push(phrase);
        } else {
            parts.push(format!("({phrase} OR \"{escaped}\"*)"));
        }
    }
    if parts.is_empty() {
        return None;
    }
    // 多词优先 AND 精确交集；超过 3 个长句词时改用 OR 交由 BM25 与动态权重排序，避免单字未命中导致 FTS 零结果
    if parts.len() <= 3 {
        Some(parts.join(" AND "))
    } else {
        Some(parts.join(" OR "))
    }
}

/// 自适应语义噪声截断：基于库内真实得分均值、标准差与 Top-1 相对落差，替代固定 0.08 噪声地板。
pub fn adaptive_semantic_floor(top1: f32, mean: f32, std_dev: f32) -> f32 {
    let z_gate = mean + 1.35 * std_dev;
    let rel_gate = top1 * 0.64;
    z_gate.max(rel_gate).clamp(0.055, 0.24)
}

#[derive(Debug, Clone, Default)]
pub struct ScoredCandidate {
    pub score: f32,
    pub channels: Vec<&'static str>,
    pub best_channel: &'static str,
    pub best_channel_score: f32,
    pub raw_semantic: Option<f32>,
}

pub struct ScoreAccumulator {
    weights: DynamicWeights,
    entries: HashMap<String, ScoredCandidate>,
}

impl ScoreAccumulator {
    pub fn new(intent: QueryIntent) -> Self {
        Self {
            weights: weights_for_intent(intent),
            entries: HashMap::new(),
        }
    }

    pub fn add(&mut self, asset_id: String, channel: &'static str, normalized_strength: f32) {
        let w = match channel {
            "filename" | "camera" | "date" => self.weights.exact_meta,
            "person" => self.weights.person,
            "fts" | "ocr" | "location" | "transcript" => self.weights.fts,
            "user_tag" => self.weights.user_tag,
            "personal" => self.weights.personal_proto,
            "semantic" => self.weights.semantic,
            "fuzzy" => self.weights.fuzzy,
            _ => 0.75,
        };
        let delta = (normalized_strength.clamp(0.0, 1.5)) * w;
        let entry = self.entries.entry(asset_id).or_default();
        entry.score += delta;
        if !entry.channels.contains(&channel) {
            entry.channels.push(channel);
        }
        if delta > entry.best_channel_score {
            entry.best_channel_score = delta;
            entry.best_channel = channel;
        }
        if channel == "semantic" {
            entry.raw_semantic = Some(normalized_strength);
        }
    }

    pub fn remove_rejected(&mut self, rejected: &HashSet<String>) {
        for id in rejected {
            self.entries.remove(id);
        }
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// 跨通道共振加分（同时命中词法+语义或人物+地点等 2+ 独立通道的结果自动提权）并输出排序结果。
    pub fn finalize(self) -> Vec<(String, ScoredCandidate)> {
        let mut list: Vec<(String, ScoredCandidate)> = self
            .entries
            .into_iter()
            .map(|(id, mut cand)| {
                if cand.channels.len() > 1 {
                    let bonus = 0.18 * (cand.channels.len() - 1).min(3) as f32;
                    cand.score += bonus;
                }
                (id, cand)
            })
            .collect();
        list.sort_by(|a, b| b.1.score.total_cmp(&a.1.score).then_with(|| a.0.cmp(&b.0)));
        list
    }
}

pub fn match_meta_json(cand: &ScoredCandidate) -> Value {
    json!({
        "score": (cand.score * 1000.0).round() / 1000.0,
        "primary_channel": cand.best_channel,
        "channels": cand.channels,
    })
}

pub fn best_fuzzy_match(term: &str, haystack: &str, tokens: &[&str]) -> f64 {
    if haystack.contains(term) {
        return 1.0;
    }
    let mut best = 0.0f64;
    let term_char_len = term.chars().count();
    let mut slice_buf = String::with_capacity(term.len() + 8);
    let mut char_buf: Vec<char> = Vec::with_capacity(32);
    for tok in tokens {
        let jw = strsim::jaro_winkler(term, tok);
        if jw > best {
            best = jw;
        }
        if term_char_len < 2 {
            continue;
        }
        char_buf.clear();
        char_buf.extend(tok.chars());
        if char_buf.len() > term_char_len && char_buf.len() <= 80 {
            for win in char_buf.windows(term_char_len) {
                slice_buf.clear();
                for &ch in win {
                    slice_buf.push(ch);
                }
                let dist = strsim::levenshtein(term, &slice_buf);
                let sim = 1.0 - (dist as f64 / term_char_len as f64);
                if sim > best {
                    best = sim;
                }
            }
        }
    }
    best
}
