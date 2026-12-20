use crate::{scheduler::upsert_signal, semantic_tags::rebuild_asset_tags_fts};
use anyhow::{anyhow, Result};
use rusqlite::{params, OptionalExtension, Transaction};
use serde_json::{json, Value};
use std::collections::BTreeSet;

pub const CAP_PRIVACY_GUARD: (&str, &str) = ("privacy_guard", "v3");
pub const CAP_PRIVACY_GUARD_NSFW: (&str, &str) = ("privacy_guard", "v3_nsfw");

/// 当用户下载并启用专用 NSFW 包后，能力版本自动升至 v3_nsfw，触发历史图片自动补跑敏感审核。
pub fn active_privacy_cap() -> (&'static str, &'static str) {
    #[cfg(target_os = "macos")]
    if crate::onnx_nsfw::nsfw_available() {
        return CAP_PRIVACY_GUARD_NSFW;
    }
    CAP_PRIVACY_GUARD
}

#[derive(Debug, Clone, Default)]
pub struct PrivacyReport {
    pub nsfw_level: &'static str,
    pub nsfw_score: f32,
    pub nsfw_margin: f32,
    pub document_types: Vec<String>,
    pub is_document_or_receipt: bool,
    pub has_sensitive_id: bool,
    pub suggest_vault: bool,
    pub reasons: Vec<String>,
}

/// 兼容旧调用签名（不传专用 NSFW 概率时仅运行高精 OCR 证件/票据识别，绝不用通用 SigLIP2 瞎猜敏感画面）。
pub fn evaluate_privacy_and_documents(
    ocr_text: &str,
    auto_tags: &[String],
    _embedding: Option<&[f32]>,
) -> PrivacyReport {
    evaluate_privacy_with_nsfw(ocr_text, auto_tags, None)
}

/// 纯本地离线分析：
/// 1. 严格 OCR 硬证据识别证件/票据（含 GB 11643-1999 身份证 18 位校验码、银行卡 Luhn、发票/车票/小票/合同）；
/// 2. 专用本地 NSFW 分类器（Falconsai ViT INT8 ONNX）输出敏感概率；未安装专用模型时保持 `safe`，绝不误报日常/面团/聚餐照。
pub fn evaluate_privacy_with_nsfw(
    ocr_text: &str,
    auto_tags: &[String],
    dedicated_nsfw_prob: Option<f32>,
) -> PrivacyReport {
    let mut doc_types: BTreeSet<String> = BTreeSet::new();
    let mut has_sensitive_id = false;
    let mut reasons: Vec<String> = Vec::new();

    let ocr_norm = ocr_text.trim();
    let ocr_upper = ocr_norm.to_uppercase();
    let ocr_char_count = ocr_norm.chars().count();

    if !ocr_norm.is_empty() {
        if ocr_norm.contains("公民身份号码")
            || ocr_norm.contains("居民身份证")
            || has_valid_prc_id_number(ocr_norm)
        {
            doc_types.insert("身份证".into());
            doc_types.insert("证件卡证".into());
            has_sensitive_id = true;
            reasons.push("检测到敏感证件：身份证".into());
        }
        if ocr_norm.contains("中华人民共和国护照")
            || (ocr_upper.contains("PASSPORT") && (ocr_upper.contains("P<") || ocr_norm.contains("护照")))
        {
            doc_types.insert("护照".into());
            doc_types.insert("证件卡证".into());
            has_sensitive_id = true;
            reasons.push("检测到敏感证件：护照".into());
        }
        if ocr_norm.contains("机动车驾驶证") || ocr_norm.contains("准驾车型") {
            doc_types.insert("驾驶证".into());
            doc_types.insert("证件卡证".into());
            has_sensitive_id = true;
            reasons.push("检测到敏感证件：驾驶证".into());
        }
        if has_bank_card_pattern(ocr_norm, &ocr_upper) {
            doc_types.insert("银行卡".into());
            doc_types.insert("证件卡证".into());
            has_sensitive_id = true;
            reasons.push("检测到敏感卡片：银行卡".into());
        }
        if ocr_norm.contains("增值税")
            || ocr_norm.contains("电子普通发票")
            || ocr_norm.contains("电子专用发票")
            || ocr_norm.contains("发票代码")
            || ocr_norm.contains("发票号码")
            || ocr_norm.contains("价税合计")
            || (ocr_norm.contains("税务局") && ocr_norm.contains("发票"))
        {
            doc_types.insert("发票".into());
            doc_types.insert("发票票据".into());
        }
        if ocr_norm.contains("登机牌")
            || ocr_upper.contains("BOARDING PASS")
            || ocr_norm.contains("检票口")
            || ocr_norm.contains("铁路电子客票")
            || ((ocr_norm.contains("二等座") || ocr_norm.contains("一等座") || ocr_norm.contains("商务座"))
                && (ocr_norm.contains("站") || ocr_norm.contains("车次") || ocr_norm.contains("开")))
        {
            doc_types.insert("车票机票".into());
        }
        let has_money_token = ocr_norm.contains('¥')
            || ocr_norm.contains('￥')
            || ocr_upper.contains("RMB")
            || ocr_norm.contains("元")
            || ocr_norm.contains(".00");
        if ocr_norm.contains("实付金额")
            || ocr_norm.contains("消费小票")
            || ocr_norm.contains("收银员")
            || ((ocr_norm.contains("合计") || ocr_norm.contains("小计") || ocr_norm.contains("实收"))
                && has_money_token
                && ocr_char_count >= 12)
        {
            doc_types.insert("购物小票".into());
            doc_types.insert("发票票据".into());
        }
        if (ocr_norm.contains("甲方") && ocr_norm.contains("乙方"))
            || ocr_norm.contains("合同编号")
            || ocr_norm.contains("毕业证书")
            || ocr_norm.contains("学位证书")
            || ocr_norm.contains("荣誉证书")
            || ocr_norm.contains("不动产权证")
        {
            doc_types.insert("合同证书".into());
        }
    }

    // 2. 视觉标签仅在“已存在可读 OCR 文字（>=18 字符）且非聚餐/风景强场景”时作补充（不将“人像特写”列入安全豁免，防止压低私密/敏感人像召回）
    let strong_non_doc_scene = auto_tags.iter().any(|t| {
        matches!(
            t.as_str(),
            "美食餐饮" | "甜品烘焙" | "咖啡饮品" | "多人合影" | "山水自然"
                | "建筑街景" | "航拍俯视" | "城市夜景" | "公园绿植" | "海边海景" | "日出日落"
        )
    });
    if ocr_char_count >= 18 && !strong_non_doc_scene {
        for tag in auto_tags {
            if matches!(tag.as_str(), "发票票据" | "车票机票" | "合同证书") {
                doc_types.insert(tag.clone());
            }
        }
    }

    // 3. 专用 NSFW 分类器分级（结合强文本/文档/聚餐场景防误报抑制）
    let has_safe_doc_or_scene = !doc_types.is_empty() || ocr_char_count >= 24 || strong_non_doc_scene;
    let (nsfw_level, nsfw_score, nsfw_margin) = match dedicated_nsfw_prob {
        Some(p) => {
            let explicit_th = if has_safe_doc_or_scene { 0.96 } else { 0.88 };
            let suggestive_th = if has_safe_doc_or_scene { 0.92 } else { 0.72 };
            if p >= explicit_th {
                ("explicit", p, p - explicit_th)
            } else if p >= suggestive_th {
                ("suggestive", p, p - suggestive_th)
            } else {
                ("safe", p, p - suggestive_th)
            }
        }
        None => ("safe", 0.0, 0.0),
    };

    if nsfw_level == "explicit" {
        reasons.push("专用安全模型检测到疑似成人/裸露敏感画面，建议移入私密保险箱".into());
    } else if nsfw_level == "suggestive" {
        reasons.push("专用安全模型检测到疑似私密画面，建议复核或移入保险箱".into());
    }

    let is_document_or_receipt = !doc_types.is_empty();
    let suggest_vault = has_sensitive_id || nsfw_level != "safe";

    PrivacyReport {
        nsfw_level,
        nsfw_score,
        nsfw_margin,
        document_types: doc_types.into_iter().collect(),
        is_document_or_receipt,
        has_sensitive_id,
        suggest_vault,
        reasons,
    }
}

/// 持久化隐私/证件检测结果（保留用户已手动标记为安全的 `user_reviewed_safe` 状态）。
pub fn persist_privacy_report(
    tx: &Transaction<'_>,
    asset_id: &str,
    report: &PrivacyReport,
    now: &str,
) -> Result<()> {
    let sig_id = format!("signal-{asset_id}-privacy-guard");
    let already_safe: bool = tx
        .query_row(
            "SELECT json_extract(payload_json, '$.user_reviewed_safe') FROM asset_signals WHERE signal_id = ?1",
            [&sig_id],
            |r| r.get::<_, Option<bool>>(0),
        )
        .optional()?
        .flatten()
        .unwrap_or(false);

    let effective_suggest = report.suggest_vault && !already_safe;
    let payload = json!({
        "nsfw_level": report.nsfw_level,
        "nsfw_score": (report.nsfw_score * 1000.0).round() / 1000.0,
        "nsfw_margin": (report.nsfw_margin * 1000.0).round() / 1000.0,
        "document_types": report.document_types,
        "is_document_or_receipt": report.is_document_or_receipt,
        "has_sensitive_id": report.has_sensitive_id,
        "suggest_vault": effective_suggest,
        "user_reviewed_safe": already_safe,
        "reasons": report.reasons,
    });
    let summary = report.document_types.join(" ");
    upsert_signal(
        tx,
        &sig_id,
        asset_id,
        "exif_extended",
        "potags_privacy_guard",
        "3",
        Some(if report.suggest_vault { 0.9 } else { 0.1 }),
        Some(&summary),
        &payload.to_string(),
        now,
    )?;
    let cap = active_privacy_cap();
    tx.execute(
        "INSERT OR REPLACE INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
         VALUES(?1, ?2, ?3, 'done', ?4)",
        params![asset_id, cap.0, cap.1, now],
    )?;
    rebuild_asset_tags_fts(tx, asset_id)
}

/// 允许前端在“待检私密建议”中对某张照片点“标记为安全/忽略建议”（`action: "mark_safe"`）。
pub fn apply_privacy_guard_action(
    tx: &Transaction<'_>,
    asset_id: &str,
    payload: &Value,
    now: &str,
) -> Result<Value> {
    let action = payload.get("action").and_then(Value::as_str).unwrap_or("");
    if action != "mark_safe" {
        return Err(anyhow!("INVALID_PARAMS"));
    }
    let sig_id = format!("signal-{asset_id}-privacy-guard");
    let raw: Option<String> = tx
        .query_row("SELECT payload_json FROM asset_signals WHERE signal_id = ?1", [&sig_id], |r| r.get(0))
        .optional()?;
    let mut doc = raw
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .unwrap_or_else(|| json!({ "nsfw_level": "safe", "document_types": [], "is_document_or_receipt": false, "has_sensitive_id": false }));
    doc["user_reviewed_safe"] = json!(true);
    doc["suggest_vault"] = json!(false);
    upsert_signal(
        tx, &sig_id, asset_id, "exif_extended", "potags_privacy_guard",
        "3", Some(0.0), Some(""), &doc.to_string(), now,
    )?;
    Ok(doc)
}

/// 严格按 GB 11643-1999 校验 18 位中国居民身份证号（含日期合法性与模 11 加权校验码，过滤 18 位订单号/运单号）。
fn has_valid_prc_id_number(text: &str) -> bool {
    const WEIGHTS: [u32; 17] = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2];
    const CHECK: [u8; 11] = [b'1', b'0', b'X', b'9', b'8', b'7', b'6', b'5', b'4', b'3', b'2'];
    let bytes = text.as_bytes();
    if bytes.len() < 18 {
        return false;
    }
    for i in 0..=bytes.len() - 18 {
        if i > 0 && bytes[i - 1].is_ascii_digit() {
            continue;
        }
        if i + 18 < bytes.len() && bytes[i + 18].is_ascii_alphanumeric() {
            continue;
        }
        let win = &bytes[i..i + 18];
        if !(b'1'..=b'8').contains(&win[0]) || !win[1..17].iter().all(u8::is_ascii_digit) {
            continue;
        }
        let year = (win[6] - b'0') as u32 * 1000
            + (win[7] - b'0') as u32 * 100
            + (win[8] - b'0') as u32 * 10
            + (win[9] - b'0') as u32;
        let month = (win[10] - b'0') as u32 * 10 + (win[11] - b'0') as u32;
        let day = (win[12] - b'0') as u32 * 10 + (win[13] - b'0') as u32;
        let is_leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
        let max_day = match month {
            1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
            4 | 6 | 9 | 11 => 30,
            2 if is_leap => 29,
            2 => 28,
            _ => continue,
        };
        if !(1900..=2099).contains(&year) || !(1..=max_day).contains(&day) {
            continue;
        }
        let sum: u32 = win[..17]
            .iter()
            .zip(WEIGHTS)
            .map(|(&b, w)| (b - b'0') as u32 * w)
            .sum();
        let expected = CHECK[(sum % 11) as usize];
        if win[17].to_ascii_uppercase() == expected {
            return true;
        }
    }
    false
}

fn has_bank_card_pattern(text: &str, upper: &str) -> bool {
    let has_brand = text.contains("银联")
        || text.contains("银行卡")
        || upper.contains("UNIONPAY")
        || upper.contains("VISA")
        || upper.contains("MASTERCARD");
    let digits: String = text.chars().filter(|c| c.is_ascii_digit()).collect();
    if digits.len() < 16 {
        return false;
    }
    let mut run = String::new();
    let mut seg_len = 0usize;
    for ch in text.chars() {
        if ch.is_ascii_digit() {
            run.push(ch);
            seg_len += 1;
        } else if (ch == ' ' || ch == '-') && seg_len >= 4 {
            // 仅允许标准 4 位及以上分段跨空格/横杠拼接，避免同行日期/价格误拼为 16 位卡号
            seg_len = 0;
        } else {
            if check_card_run(&run, has_brand) {
                return true;
            }
            run.clear();
            seg_len = 0;
        }
    }
    check_card_run(&run, has_brand)
}

fn check_card_run(run: &str, has_brand: bool) -> bool {
    if !(16..=19).contains(&run.len()) {
        return false;
    }
    (has_brand || run.starts_with("62")) && luhn_valid(run)
}

fn luhn_valid(digits: &str) -> bool {
    let mut sum = 0u32;
    let mut alt = false;
    for b in digits.bytes().rev() {
        let mut n = (b - b'0') as u32;
        if alt {
            n *= 2;
            if n > 9 {
                n -= 9;
            }
        }
        sum += n;
        alt = !alt;
    }
    sum % 10 == 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_prc_id_invoice_ticket_and_bank_card() {
        let id_rep = evaluate_privacy_and_documents("居民身份证 公民身份号码 11010519900101123X", &[], None);
        assert!(id_rep.has_sensitive_id);
        assert!(id_rep.suggest_vault);
        assert!(id_rep.document_types.iter().any(|t| t == "身份证"));

        // 普通 18 位非国标校验码订单号不得误判为身份证
        let order_rep = evaluate_privacy_and_documents("快递单号 110105199001011230", &[], None);
        assert!(!order_rep.has_sensitive_id);

        // 零 OCR 聚餐照即使带视觉标签也不得误判为合同证书或敏感证件
        let dinner_rep = evaluate_privacy_and_documents("", &["美食餐饮".into(), "合同证书".into(), "证件卡证".into()], None);
        assert!(!dinner_rep.has_sensitive_id);
        assert!(!dinner_rep.is_document_or_receipt);
        assert!(!dinner_rep.suggest_vault);

        let inv_rep = evaluate_privacy_and_documents("电子普通发票 发票号码 12345678 价税合计 128.00", &[], None);
        assert!(inv_rep.is_document_or_receipt);
        assert!(!inv_rep.has_sensitive_id);
        assert!(inv_rep.document_types.iter().any(|t| t == "发票"));

        let tkt_rep = evaluate_privacy_and_documents("BOARDING PASS 登机牌 检票口 B12", &[], None);
        assert!(tkt_rep.document_types.iter().any(|t| t == "车票机票"));

        let visa_rep = evaluate_privacy_and_documents("VISA 4242 4242 4242 4242", &[], None);
        assert!(visa_rep.has_sensitive_id);
        assert!(visa_rep.document_types.iter().any(|t| t == "银行卡"));

        // 专用 NSFW 概率阈值分级验证
        let safe_nsfw = evaluate_privacy_with_nsfw("", &["美食餐饮".into()], Some(0.12));
        assert_eq!(safe_nsfw.nsfw_level, "safe");
        let explicit_nsfw = evaluate_privacy_with_nsfw("", &[], Some(0.94));
        assert_eq!(explicit_nsfw.nsfw_level, "explicit");
        assert!(explicit_nsfw.suggest_vault);
    }
}
