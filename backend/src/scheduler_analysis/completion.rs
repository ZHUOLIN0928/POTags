use crate::{
    scheduler::complete_job_if_empty,
    semantic_tags::CAP_AUTO_TAGS,
    siglip2,
};
use anyhow::Result;
use rusqlite::Connection;

pub(super) const CAP_CORE: (&str, &str) = ("core_vision", "v2");
pub(super) const CAP_QUALITY: (&str, &str) = ("quality_dedup", "v2");
pub(super) const CAP_YOLOX: (&str, &str) = ("yolox", "2022nov");
pub(super) const CAP_FACES: (&str, &str) = ("faces_sface", "yunet_sface_v1");
pub(super) const CAP_SIGLIP2: (&str, &str) = ("siglip2", siglip2::SIGLIP2_MODEL_NAME);

pub(super) fn active_capabilities_filtered(pause_core: bool, pause_siglip: bool) -> Vec<(&'static str, &'static str)> {
    let mut caps = Vec::new();
    if !pause_core {
        caps.extend_from_slice(&[CAP_CORE, CAP_QUALITY, crate::privacy_guard::active_privacy_cap()]);
        if crate::onnx_analysis::yolo_available() {
            caps.push(CAP_YOLOX);
        }
        if crate::onnx_analysis::faces_available() {
            caps.push(CAP_FACES);
        }
    }
    if !pause_siglip && siglip2::vision_available() {
        caps.push(CAP_SIGLIP2);
        if siglip2::text_available() {
            caps.push(CAP_AUTO_TAGS);
        }
    }
    caps
}

pub(super) fn predicate_for_caps(caps: &[(&str, &str)]) -> String {
    let clauses: Vec<String> = caps
        .iter()
        .map(|(cap, ver)| {
            format!(
                "NOT EXISTS (SELECT 1 FROM analysis_capability_state c
                             WHERE c.asset_id = f.asset_id AND c.capability = '{cap}'
                               AND c.model_version = '{ver}' AND c.status IN ('done', 'failed'))"
            )
        })
        .collect();
    format!("({})", clauses.join(" OR "))
}

pub(crate) fn complete_analysis_jobs_if_empty(
    conn: &Connection,
    library_id: &str,
    now: &str,
) -> Result<()> {
    if !crate::scheduler::can_complete_library_jobs(conn, library_id)? {
        return Ok(());
    }
    // 核心视觉/OCR/溯源/隐私完成状态独立于可选的 SigLIP2/ONNX 语义模型，不被缺失或暂停的语义模型卡住
    let core_missing = predicate_for_caps(&[CAP_CORE, CAP_QUALITY, crate::privacy_guard::active_privacy_cap()]);
    let core_pending = format!(
        "SELECT 1 FROM file_instances f
         JOIN watch_roots r ON r.root_id = f.watch_root_id
         JOIN logical_assets a ON a.asset_id = f.asset_id
         WHERE r.library_id = ?2 AND r.is_online = 1 AND f.role = 'primary'
           AND f.hash_state IN ('pending', 'verified')
           AND a.vault_state = 'none' AND a.is_deleted = 0
           AND ((a.media_kind != 'video' AND {core_missing})
                OR (a.media_kind = 'video' AND NOT EXISTS (
                    SELECT 1 FROM analysis_capability_state c
                    WHERE c.asset_id = f.asset_id
                      AND c.capability = '{vcap}' AND c.model_version = '{vver}'
                      AND c.status IN ('done', 'failed')
                )))",
        vcap = crate::video_analysis::CAP_VIDEO_TIMELINE.0,
        vver = crate::video_analysis::CAP_VIDEO_TIMELINE.1,
    );
    for kind in ["ocr_extract", "ai_provenance"] {
        complete_job_if_empty(conn, library_id, kind, &core_pending, now)?;
    }
    if siglip2::vision_available() {
        let sem_pending = format!(
            "SELECT 1 FROM file_instances f
             JOIN watch_roots r ON r.root_id = f.watch_root_id
             JOIN logical_assets a ON a.asset_id = f.asset_id
             WHERE r.library_id = ?2 AND r.is_online = 1 AND f.role = 'primary'
               AND f.hash_state IN ('pending', 'verified')
               AND a.vault_state = 'none' AND a.is_deleted = 0
               AND ((a.media_kind != 'video' AND NOT EXISTS (
                        SELECT 1 FROM analysis_capability_state c
                        WHERE c.asset_id = f.asset_id AND c.capability = '{scap}'
                          AND c.model_version = '{sver}' AND c.status IN ('done', 'failed')
                    ))
                    OR (a.media_kind = 'video' AND NOT EXISTS (
                        SELECT 1 FROM analysis_capability_state c
                        WHERE c.asset_id = f.asset_id AND c.capability = '{vcap}'
                          AND c.model_version = '{vver}' AND c.status IN ('done', 'failed')
                    )))",
            scap = CAP_SIGLIP2.0,
            sver = CAP_SIGLIP2.1,
            vcap = crate::video_analysis::CAP_VIDEO_SIGLIP2.0,
            vver = crate::video_analysis::CAP_VIDEO_SIGLIP2.1,
        );
        complete_job_if_empty(conn, library_id, "semantic_embed", &sem_pending, now)?;
    } else {
        let msg = if !siglip2::vision_installed() {
            "未检测到 SigLIP2 模型文件，请在设置中下载"
        } else {
            "已关闭 SigLIP2 模型推理开关"
        };
        let _ = conn.execute(
            "UPDATE background_jobs SET status = 'paused', current_item_label = ?1, updated_at = ?2
             WHERE library_id = ?3 AND job_type = 'semantic_embed' AND status IN ('queued', 'running')",
            rusqlite::params![msg, now, library_id],
        );
    }
    Ok(())
}
