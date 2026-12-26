use anyhow::{Context, Result};
use rusqlite::Connection;

/// 增量 Schema 升级与断点续传表（完全向后兼容既有 SQLite 数据库，绝不破坏冻结的 schema_v1.sql）。
pub const EXTENDED_SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS job_checkpoints (
    library_id TEXT NOT NULL,
    job_type TEXT NOT NULL,
    phase TEXT NOT NULL DEFAULT 'running',
    cursor_json TEXT NOT NULL DEFAULT '{}',
    processed_items INTEGER NOT NULL DEFAULT 0,
    total_items INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT NOT NULL,
    PRIMARY KEY(library_id, job_type)
);
CREATE INDEX IF NOT EXISTS idx_job_checkpoints_lib
    ON job_checkpoints(library_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_face_obs_asset_identity
    ON analysis_face_observations(asset_id, identity_id);
CREATE INDEX IF NOT EXISTS idx_face_obs_lib_identity
    ON analysis_face_observations(library_id, identity_id);
CREATE INDEX IF NOT EXISTS idx_video_segments_lib_updated
    ON analysis_video_segments(library_id, updated_at) WHERE vector_blob IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_files_root_role_state
    ON file_instances(watch_root_id, role, hash_state, asset_id);
CREATE INDEX IF NOT EXISTS idx_signals_priv_doc
    ON asset_signals(asset_id)
    WHERE extractor_name = 'potags_privacy_guard' AND json_extract(payload_json, '$.is_document_or_receipt') = 1;
CREATE INDEX IF NOT EXISTS idx_signals_priv_vault
    ON asset_signals(asset_id)
    WHERE extractor_name = 'potags_privacy_guard' AND json_extract(payload_json, '$.suggest_vault') = 1;
CREATE INDEX IF NOT EXISTS idx_signals_qr_active
    ON asset_signals(asset_id)
    WHERE extractor_name = 'apple_vision_qr' AND json_extract(payload_json, '$.has_qr_code') = 1;
";

const INTERNAL_SCHEMA_REV: &str = "3";

pub fn apply_migrations(conn: &Connection) -> Result<()> {
    let rev_ok = conn
        .query_row(
            "SELECT value = ?1 FROM schema_meta WHERE key = 'backend_internal_schema_rev'",
            [INTERNAL_SCHEMA_REV],
            |r| r.get::<_, bool>(0),
        )
        .unwrap_or(false);
    let has_checkpoints = rev_ok
        && conn
            .query_row(
                "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='job_checkpoints')",
                [],
                |r| r.get::<_, bool>(0),
            )
            .unwrap_or(false);
    if rev_ok && has_checkpoints {
        return Ok(());
    }

    conn.execute_batch("DROP INDEX IF EXISTS idx_signals_qr_active;")
        .context("重建二维码部分索引失败")?;
    conn.execute_batch(EXTENDED_SCHEMA)
        .context("创建断点续传表与人脸复合索引失败")?;

    // 人物聚类模型增强列（紧凑二进制向量、多子原型、负反馈计数与自适应阈值）
    ensure_column(conn, "analysis_face_identities", "embedding_blob", "BLOB")?;
    ensure_column(conn, "analysis_face_identities", "sub_prototypes_blob", "BLOB")?;
    ensure_column(conn, "analysis_face_identities", "adaptive_threshold", "REAL")?;
    ensure_column(
        conn,
        "analysis_face_identities",
        "negative_count",
        "INTEGER NOT NULL DEFAULT 0",
    )?;

    ensure_column(conn, "analysis_face_observations", "embedding_blob", "BLOB")?;
    ensure_column(
        conn,
        "analysis_face_observations",
        "quality_score",
        "REAL NOT NULL DEFAULT 1.0",
    )?;
    ensure_column(
        conn,
        "analysis_face_observations",
        "is_user_confirmed",
        "INTEGER NOT NULL DEFAULT 0",
    )?;

    // 负反馈排斥记录同步持久化被移出人脸的二进制向量，用于跨照片负原型排斥
    ensure_column(conn, "analysis_face_rejections", "embedding_blob", "BLOB")?;

    conn.execute_batch(
        "DROP INDEX IF EXISTS idx_semantic_vectors_lib_model;
         DROP INDEX IF EXISTS idx_analysis_face_observations_identity;
         DROP INDEX IF EXISTS idx_analysis_face_identities_library;
         DROP INDEX IF EXISTS idx_assets_lib_del_cap;
         DROP INDEX IF EXISTS idx_assets_lib_vault_ts;
         UPDATE analysis_face_observations
         SET embedding_json = '[]'
         WHERE embedding_blob IS NOT NULL AND length(embedding_json) > 4;
         INSERT OR REPLACE INTO schema_meta(key, value) VALUES('backend_internal_schema_rev', '3');",
    )
    .context("清理冗余索引与人脸 JSON 冗余字段失败")?;

    Ok(())
}

fn ensure_column(conn: &Connection, table: &str, column: &str, col_def: &str) -> Result<()> {
    let mut stmt = conn.prepare(&format!("PRAGMA table_info({table})"))?;
    let mut exists = false;
    let mut rows = stmt.query([])?;
    while let Some(row) = rows.next()? {
        let name: String = row.get(1)?;
        if name == column {
            exists = true;
            break;
        }
    }
    if !exists {
        conn.execute(
            &format!("ALTER TABLE {table} ADD COLUMN {column} {col_def}"),
            [],
        )
        .with_context(|| format!("为 {table} 增量添加列 {column} 失败"))?;
    }
    Ok(())
}
