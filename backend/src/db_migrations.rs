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
";

pub fn apply_migrations(conn: &Connection) -> Result<()> {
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
