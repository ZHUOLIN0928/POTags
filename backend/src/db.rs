use anyhow::{Context, Result};
use rusqlite::{params, Connection, OptionalExtension, Transaction};
use std::path::{Path, PathBuf};

pub const SCHEMA_V1: &str = include_str!("../../contracts/db/schema_v1.sql");

/// 后端内部扩展表与覆盖索引（不修改冻结契约 schema_v1.sql 原表结构）
pub const ANALYSIS_SCHEMA: &str = "
CREATE TABLE IF NOT EXISTS analysis_face_identities (
    identity_id TEXT PRIMARY KEY,
    library_id TEXT NOT NULL,
    display_name TEXT,
    embedding_json TEXT NOT NULL,
    sample_count INTEGER NOT NULL,
    user_labeled INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS analysis_face_observations (
    asset_id TEXT NOT NULL,
    face_ordinal INTEGER NOT NULL,
    library_id TEXT NOT NULL,
    identity_id TEXT NOT NULL,
    embedding_json TEXT NOT NULL,
    bbox_json TEXT NOT NULL,
    confidence REAL NOT NULL,
    created_at TEXT NOT NULL,
    PRIMARY KEY(asset_id, face_ordinal)
);

-- 紧致二进制语义向量索引（小端 f32 BLOB，比 JSON 体积小 5x、检索快 20x）
CREATE TABLE IF NOT EXISTS analysis_semantic_vectors (
    asset_id TEXT NOT NULL,
    library_id TEXT NOT NULL,
    model_name TEXT NOT NULL,
    dim INTEGER NOT NULL,
    vector_blob BLOB NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY(asset_id, model_name)
);

-- 感知哈希与清晰度快速索引表（支持近似重复聚类与快速模糊筛选）
CREATE TABLE IF NOT EXISTS analysis_media_fingerprints (
    asset_id TEXT PRIMARY KEY,
    library_id TEXT NOT NULL,
    phash_u64 INTEGER NOT NULL,
    dhash_u64 INTEGER NOT NULL,
    sharpness_score REAL NOT NULL,
    exposure_score REAL NOT NULL,
    aesthetic_score REAL,
    is_blurry INTEGER NOT NULL DEFAULT 0,
    dup_group_id TEXT,
    dup_kind TEXT,
    updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_media_fp_lib_blur
    ON analysis_media_fingerprints(library_id, is_blurry);
CREATE INDEX IF NOT EXISTS idx_media_fp_lib_group
    ON analysis_media_fingerprints(library_id, dup_group_id);

-- 按能力与模型版本记录分析完成状态（支持显式重跑与下载模型后的历史资产补跑）
CREATE TABLE IF NOT EXISTS analysis_capability_state (
    asset_id TEXT NOT NULL,
    capability TEXT NOT NULL,
    model_version TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'done',
    updated_at TEXT NOT NULL,
    PRIMARY KEY(asset_id, capability)
);
CREATE INDEX IF NOT EXISTS idx_cap_state_cap_ver
    ON analysis_capability_state(capability, model_version);

-- 视频代表关键帧时间轴索引（复用照片管线 OCR/目标/SigLIP2，支持搜画面或文字精准跳转至秒级时间戳）
CREATE TABLE IF NOT EXISTS analysis_video_segments (
    asset_id TEXT NOT NULL,
    segment_idx INTEGER NOT NULL,
    library_id TEXT NOT NULL,
    start_ms INTEGER NOT NULL,
    end_ms INTEGER NOT NULL,
    keyframe_ms INTEGER NOT NULL,
    sharpness_score REAL NOT NULL,
    has_audio_activity INTEGER NOT NULL DEFAULT 0,
    ocr_text TEXT NOT NULL DEFAULT '',
    objects_json TEXT NOT NULL DEFAULT '[]',
    vector_blob BLOB,
    updated_at TEXT NOT NULL,
    PRIMARY KEY(asset_id, segment_idx)
);
CREATE INDEX IF NOT EXISTS idx_video_segments_lib_asset
    ON analysis_video_segments(library_id, asset_id);

-- 视频本地离线语音转文字（ASR）分段时间轴索引（支持搜台词/讲解内容精准跳转至秒级时间戳）
CREATE TABLE IF NOT EXISTS analysis_video_transcripts (
    asset_id TEXT NOT NULL,
    segment_idx INTEGER NOT NULL,
    library_id TEXT NOT NULL,
    start_ms INTEGER NOT NULL,
    end_ms INTEGER NOT NULL,
    text TEXT NOT NULL,
    confidence REAL NOT NULL DEFAULT 0.0,
    locale TEXT NOT NULL DEFAULT 'zh-CN',
    engine TEXT NOT NULL DEFAULT 'apple_speech_on_device',
    updated_at TEXT NOT NULL,
    PRIMARY KEY(asset_id, segment_idx)
);
CREATE INDEX IF NOT EXISTS idx_video_transcripts_lib_asset
    ON analysis_video_transcripts(library_id, asset_id);

-- 私密保险箱配置（仅存 Argon2id 盐值与 AEAD 封装后的主密钥，永不明文落盘主密钥）
CREATE TABLE IF NOT EXISTS analysis_vault_config (
    library_id TEXT PRIMARY KEY,
    kdf_algorithm TEXT NOT NULL DEFAULT 'argon2id',
    m_cost INTEGER NOT NULL,
    t_cost INTEGER NOT NULL,
    p_cost INTEGER NOT NULL,
    salt_hex TEXT NOT NULL,
    wrapped_key_pass BLOB NOT NULL,
    touch_id_enabled INTEGER NOT NULL DEFAULT 0,
    bio_salt_hex TEXT,
    wrapped_key_bio BLOB,
    auto_lock_secs INTEGER NOT NULL DEFAULT 600,
    updated_at TEXT NOT NULL
);

-- 私密保险箱加密文件条目（记录原始监听根与相对路径，支持移出时 100% 无损放回原位）
CREATE TABLE IF NOT EXISTS analysis_vault_entries (
    entry_id TEXT PRIMARY KEY,
    library_id TEXT NOT NULL,
    asset_id TEXT NOT NULL,
    file_id TEXT NOT NULL,
    watch_root_id TEXT NOT NULL,
    orig_rel_path TEXT NOT NULL,
    orig_byte_size INTEGER NOT NULL,
    vault_rel_path TEXT NOT NULL,
    thumb_vault_rel_path TEXT,
    moved_in_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_vault_entries_lib_asset
    ON analysis_vault_entries(library_id, asset_id);

-- 人物收藏、隐藏与自定义封面偏好（与聚类中心解耦，零迁移风险）
CREATE TABLE IF NOT EXISTS analysis_face_prefs (
    identity_id TEXT PRIMARY KEY,
    is_favorite INTEGER NOT NULL DEFAULT 0,
    is_hidden INTEGER NOT NULL DEFAULT 0,
    cover_asset_id TEXT,
    updated_at TEXT NOT NULL
);

-- 零样本中文场景/元素词库向量缓存（复用 SigLIP2 文本编码器，重启免重复编码）
CREATE TABLE IF NOT EXISTS analysis_tag_lexicon (
    tag_key TEXT PRIMARY KEY,
    label_zh TEXT NOT NULL,
    category TEXT NOT NULL,
    model_name TEXT NOT NULL,
    vector_blob BLOB NOT NULL,
    updated_at TEXT NOT NULL
);

-- 用户手动标签、备注与负样本纠错（polarity: 1=用户确认标签, -1=排除该自动标签）
CREATE TABLE IF NOT EXISTS analysis_user_tags (
    asset_id TEXT NOT NULL,
    tag TEXT NOT NULL,
    polarity INTEGER NOT NULL DEFAULT 1,
    source TEXT NOT NULL DEFAULT 'user_manual',
    note TEXT NOT NULL DEFAULT '',
    updated_at TEXT NOT NULL,
    PRIMARY KEY(asset_id, tag)
);
CREATE INDEX IF NOT EXISTS idx_user_tags_tag_pol
    ON analysis_user_tags(tag, polarity);

-- 个人语义原型（基于冻结 SigLIP2 向量的小样本正/负中心，毫秒级增量学习且不污染主模型）
CREATE TABLE IF NOT EXISTS analysis_personal_concepts (
    library_id TEXT NOT NULL,
    tag TEXT NOT NULL,
    model_name TEXT NOT NULL,
    pos_count INTEGER NOT NULL DEFAULT 0,
    neg_count INTEGER NOT NULL DEFAULT 0,
    pos_centroid_blob BLOB,
    neg_centroid_blob BLOB,
    threshold REAL NOT NULL DEFAULT 0.62,
    updated_at TEXT NOT NULL,
    PRIMARY KEY(library_id, tag, model_name)
);
CREATE INDEX IF NOT EXISTS idx_personal_concepts_lib
    ON analysis_personal_concepts(library_id, model_name);

-- 查询热点复合覆盖索引（加速照片墙分页、相簿计数、离线筛选与调度队列扫描）
CREATE INDEX IF NOT EXISTS idx_assets_lib_del_fav
    ON logical_assets(origin_library_id, is_deleted, is_favorite);
CREATE INDEX IF NOT EXISTS idx_assets_lib_del_kind
    ON logical_assets(origin_library_id, is_deleted, media_kind);
CREATE INDEX IF NOT EXISTS idx_signals_type_asset
    ON asset_signals(signal_type, asset_id);
CREATE INDEX IF NOT EXISTS idx_signals_extractor_asset
    ON asset_signals(extractor_name, asset_id);
CREATE INDEX IF NOT EXISTS idx_files_asset_state_root
    ON file_instances(asset_id, hash_state, watch_root_id);
CREATE INDEX IF NOT EXISTS idx_jobs_lib_type_status
    ON background_jobs(library_id, job_type, status);
CREATE INDEX IF NOT EXISTS idx_assets_lib_vault_imp
    ON logical_assets(origin_library_id, is_deleted, vault_state, imported_at DESC, asset_id DESC);
CREATE INDEX IF NOT EXISTS idx_signals_ocr_nonempty
    ON asset_signals(asset_id)
    WHERE signal_type = 'ocr_text' AND length(trim(coalesce(text_summary, ''))) > 0;
CREATE TABLE IF NOT EXISTS analysis_library_policy (
    library_id TEXT PRIMARY KEY REFERENCES libraries(library_id) ON DELETE CASCADE,
    policy TEXT NOT NULL DEFAULT 'auto',
    updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS analysis_face_rejections (
    asset_id TEXT NOT NULL REFERENCES logical_assets(asset_id) ON DELETE CASCADE,
    face_ordinal INTEGER NOT NULL,
    rejected_identity_id TEXT NOT NULL,
    created_at TEXT NOT NULL,
    PRIMARY KEY(asset_id, face_ordinal, rejected_identity_id)
);
CREATE INDEX IF NOT EXISTS idx_face_rejections_identity
    ON analysis_face_rejections(rejected_identity_id);
CREATE INDEX IF NOT EXISTS idx_signals_privacy_asset
    ON asset_signals(asset_id)
    WHERE extractor_name = 'potags_privacy_guard';
CREATE INDEX IF NOT EXISTS idx_semantic_vectors_lib_model_updated
    ON analysis_semantic_vectors(library_id, model_name, updated_at);
CREATE INDEX IF NOT EXISTS idx_media_fp_lib_updated
    ON analysis_media_fingerprints(library_id, updated_at);
CREATE INDEX IF NOT EXISTS idx_files_pending_size
    ON file_instances(byte_size ASC, created_at ASC, watch_root_id)
    WHERE hash_state = 'pending';
CREATE INDEX IF NOT EXISTS idx_assets_thumb_pending
    ON logical_assets(origin_library_id, COALESCE(captured_at, imported_at) DESC, asset_id DESC)
    WHERE is_deleted = 0 AND vault_state = 'none' AND thumb_rel_path IS NULL;
CREATE INDEX IF NOT EXISTS idx_assets_lib_vault_kind
    ON logical_assets(origin_library_id, is_deleted, vault_state, media_kind);
CREATE INDEX IF NOT EXISTS idx_cap_state_asset_cap_status
    ON analysis_capability_state(asset_id, capability, status);
CREATE INDEX IF NOT EXISTS idx_jobs_lib_type_created
    ON background_jobs(library_id, job_type, created_at DESC, job_id DESC);
CREATE INDEX IF NOT EXISTS idx_face_obs_identity_asset
    ON analysis_face_observations(identity_id, asset_id);
CREATE INDEX IF NOT EXISTS idx_face_identities_lib_sort
    ON analysis_face_identities(library_id, user_labeled DESC, sample_count DESC, updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_files_root_role_lower_rel
    ON file_instances(watch_root_id, role, lower(rel_path));
CREATE TABLE IF NOT EXISTS analysis_fts_rowid (
    asset_id TEXT PRIMARY KEY,
    fts_rowid INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS analysis_payload_hashes (
    file_id TEXT PRIMARY KEY,
    asset_id TEXT NOT NULL,
    payload_hash TEXT NOT NULL,
    hash_kind TEXT NOT NULL DEFAULT 'full',
    updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_payload_hashes_hash ON analysis_payload_hashes(payload_hash);
CREATE INDEX IF NOT EXISTS idx_payload_hashes_asset ON analysis_payload_hashes(asset_id);
";

pub struct Database {
    pub conn: Connection,
    pub path: PathBuf,
}

impl Database {
    pub fn open(path: impl AsRef<Path>) -> Result<Self> {
        let path = path.as_ref().to_path_buf();
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                std::fs::create_dir_all(parent)?;
            }
        }
        let conn = Connection::open(&path)
            .with_context(|| format!("打开数据库失败: {}", path.display()))?;
        init_connection(&conn, true)?;
        Ok(Self { conn, path })
    }

    pub fn open_readonly(path: impl AsRef<Path>) -> Result<Connection> {
        let path = path.as_ref();
        let conn = Connection::open_with_flags(
            path,
            rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY
                | rusqlite::OpenFlags::SQLITE_OPEN_NO_MUTEX,
        )
        .with_context(|| format!("打开只读数据库连接失败: {}", path.display()))?;
        conn.pragma_update(None, "query_only", "ON")?;
        conn.pragma_update(None, "busy_timeout", 5000)?;
        conn.pragma_update(None, "temp_store", "MEMORY")?;
        conn.pragma_update(None, "cache_size", -16000)?;
        conn.pragma_update(None, "mmap_size", 268_435_456i64)?;
        Ok(conn)
    }

    pub fn memory() -> Result<Self> {
        let conn = Connection::open_in_memory()?;
        init_connection(&conn, false)?;
        Ok(Self {
            conn,
            path: PathBuf::from(":memory:"),
        })
    }

    pub fn now() -> String {
        chrono::Utc::now().to_rfc3339()
    }

    pub fn insert_library(&self, id: &str, name: &str) -> Result<()> {
        let now = Self::now();
        let has_primary: i64 = self.conn.query_row(
            "SELECT count(*) FROM libraries WHERE is_primary = 1 AND merge_state = 'active'",
            [],
            |row| row.get(0),
        )?;
        let is_primary = if has_primary == 0 { 1 } else { 0 };
        self.conn.execute(
            "INSERT INTO libraries(library_id, name, is_primary, created_at, updated_at)
             VALUES(?1, ?2, ?3, ?4, ?4)",
            params![id, name, is_primary, now],
        )?;
        Ok(())
    }

    pub fn insert_root(
        &self,
        id: &str,
        library_id: &str,
        name: &str,
        path: &str,
        auto_ingest: bool,
    ) -> Result<()> {
        let now = Self::now();
        self.conn.execute(
            "INSERT INTO watch_roots(root_id, library_id, display_name, abs_path, is_online, auto_ingest_new, last_seen_at, created_at)
             VALUES(?1, ?2, ?3, ?4, 1, ?5, ?6, ?6)",
            params![id, library_id, name, path, auto_ingest as i64, now],
        )?;
        Ok(())
    }

    pub fn library_exists(&self, id: &str) -> Result<bool> {
        Ok(self
            .conn
            .query_row("SELECT 1 FROM libraries WHERE library_id = ?1", [id], |_| Ok(()))
            .optional()?
            .is_some())
    }

    pub fn tx(&mut self) -> Result<Transaction<'_>> {
        Ok(self.conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?)
    }

    pub fn optimize(&self) -> Result<()> {
        self.conn.execute_batch("PRAGMA optimize;")?;
        Ok(())
    }
}

pub fn init_connection(conn: &Connection, on_disk: bool) -> Result<()> {
    conn.pragma_update(None, "foreign_keys", "ON")?;
    conn.pragma_update(None, "busy_timeout", 5000)?;
    conn.pragma_update(None, "temp_store", "MEMORY")?;
    conn.pragma_update(None, "cache_size", -32000)?;
    if on_disk {
        let page_count: i64 = conn
            .query_row("SELECT page_count FROM pragma_page_count()", [], |r| r.get(0))
            .unwrap_or(1);
        if page_count == 0 {
            conn.pragma_update(None, "page_size", 8192)?;
            conn.pragma_update(None, "auto_vacuum", "INCREMENTAL")?;
        }
        conn.pragma_update(None, "synchronous", "NORMAL")?;
        conn.pragma_update(None, "journal_size_limit", 67_108_864i64)?;
        conn.pragma_update(None, "mmap_size", 268_435_456i64)?;
    }
    if is_internal_schema_current(conn) {
        return Ok(());
    }
    conn.execute_batch(SCHEMA_V1)
        .context("执行 schema_v1.sql 失败")?;
    conn.execute_batch(include_str!("scan_index.sql"))
        .context("创建本机扫描快照表失败")?;
    conn.execute_batch(ANALYSIS_SCHEMA)
        .context("创建分析与优化索引表失败")?;
    conn.execute_batch(include_str!("batch_edit.sql"))
        .context("创建批量编辑记录失败")?;
    crate::db_migrations::apply_migrations(conn)?;
    backfill_fts_rowid(conn)?;
    Ok(())
}

fn is_internal_schema_current(conn: &Connection) -> bool {
    let rev_ok = conn
        .query_row(
            "SELECT value = '3' FROM schema_meta WHERE key = 'backend_internal_schema_rev'",
            [],
            |r| r.get::<_, bool>(0),
        )
        .unwrap_or(false);
    rev_ok
        && conn
            .query_row(
                "SELECT COUNT(*) = 4 FROM sqlite_master WHERE type='table' AND name IN ('job_checkpoints', 'scan_roots', 'scan_files', 'manual_batches')",
                [],
                |r| r.get::<_, bool>(0),
            )
            .unwrap_or(false)
}

fn backfill_fts_rowid(conn: &Connection) -> Result<()> {
    let empty: bool = conn
        .query_row("SELECT NOT EXISTS(SELECT 1 FROM analysis_fts_rowid LIMIT 1)", [], |r| r.get(0))
        .unwrap_or(false);
    if empty && conn.query_row("SELECT EXISTS(SELECT 1 FROM fts_asset_search LIMIT 1)", [], |r| r.get(0)).unwrap_or(false) {
        conn.execute(
            "INSERT OR REPLACE INTO analysis_fts_rowid(asset_id, fts_rowid) SELECT asset_id, rowid FROM fts_asset_search WHERE asset_id IS NOT NULL",
            [],
        )?;
    }
    Ok(())
}

pub fn fts_rowid_for(conn: &Connection, asset_id: &str) -> Result<Option<i64>> {
    Ok(conn.prepare_cached("SELECT fts_rowid FROM analysis_fts_rowid WHERE asset_id = ?1")?.query_row([asset_id], |r| r.get(0)).optional()?)
}

pub fn fts_upsert_rowid(conn: &Connection, asset_id: &str, rowid: i64) -> Result<()> {
    conn.prepare_cached("INSERT OR REPLACE INTO analysis_fts_rowid(asset_id, fts_rowid) VALUES(?1, ?2)")?.execute(params![asset_id, rowid])?;
    Ok(())
}

fn fts_fallback_rowid(conn: &Connection, asset_id: &str, had_stale: bool) -> Result<Option<i64>> {
    let found: Option<i64> = conn.prepare_cached("SELECT rowid FROM fts_asset_search WHERE asset_id = ?1 LIMIT 1")?.query_row([asset_id], |r| r.get(0)).optional()?;
    if let Some(rid) = found {
        fts_upsert_rowid(conn, asset_id, rid)?;
    } else if had_stale {
        let _ = conn.prepare_cached("DELETE FROM analysis_fts_rowid WHERE asset_id = ?1")?.execute([asset_id]);
    }
    Ok(found)
}

fn fts_apply_by_rowid(conn: &Connection, asset_id: &str, checked_sql: &str, rowid_sql: &str, val: &str) -> Result<(usize, Option<i64>)> {
    let cached = fts_rowid_for(conn, asset_id)?;
    if let Some(rid) = cached {
        let n = conn.prepare_cached(checked_sql)?.execute(params![val, rid, asset_id])?;
        if n > 0 { return Ok((n, Some(rid))); }
    }
    let Some(rid) = fts_fallback_rowid(conn, asset_id, cached.is_some())? else { return Ok((0, None)); };
    Ok((conn.prepare_cached(rowid_sql)?.execute(params![val, rid])?, Some(rid)))
}

pub fn fts_update_column(conn: &Connection, asset_id: &str, col: &str, value: &str) -> Result<usize> {
    anyhow::ensure!(matches!(col, "primary_filename" | "location_label" | "ocr_text" | "ai_provenance_text" | "tags_text"), "invalid fts column: {col}");
    let checked = format!("UPDATE fts_asset_search SET {col} = ?1 WHERE rowid = ?2 AND asset_id = ?3");
    let by_rid = format!("UPDATE fts_asset_search SET {col} = ?1 WHERE rowid = ?2");
    Ok(fts_apply_by_rowid(conn, asset_id, &checked, &by_rid, value)?.0)
}

pub fn fts_append_provenance(conn: &Connection, asset_id: &str, token: &str) -> Result<usize> {
    let checked = "UPDATE fts_asset_search SET ai_provenance_text = trim(coalesce(ai_provenance_text, '') || ' ' || ?1) WHERE rowid = ?2 AND asset_id = ?3";
    let by_rid = "UPDATE fts_asset_search SET ai_provenance_text = trim(coalesce(ai_provenance_text, '') || ' ' || ?1) WHERE rowid = ?2";
    Ok(fts_apply_by_rowid(conn, asset_id, checked, by_rid, token)?.0)
}

pub fn fts_delete_asset(conn: &Connection, asset_id: &str) -> Result<usize> {
    let cached = fts_rowid_for(conn, asset_id)?;
    let n = match cached {
        Some(rid) => conn.prepare_cached("DELETE FROM fts_asset_search WHERE rowid = ?1 AND asset_id = ?2")?.execute(params![rid, asset_id])?,
        None => 0,
    };
    let deleted = if n > 0 { n } else if let Some(rr) = fts_fallback_rowid(conn, asset_id, cached.is_some())? {
        conn.prepare_cached("DELETE FROM fts_asset_search WHERE rowid = ?1")?.execute([rr])?
    } else { 0 };
    let _ = conn.prepare_cached("DELETE FROM analysis_fts_rowid WHERE asset_id = ?1")?.execute([asset_id]);
    Ok(deleted)
}

pub fn fts_promote_asset_id(conn: &Connection, old: &str, canonical: &str, fresh: bool) -> Result<()> {
    if !fresh { fts_delete_asset(conn, old)?; return Ok(()); }
    let (_, rid) = fts_apply_by_rowid(
        conn, old,
        "UPDATE fts_asset_search SET asset_id = ?1 WHERE rowid = ?2 AND asset_id = ?3",
        "UPDATE fts_asset_search SET asset_id = ?1 WHERE rowid = ?2",
        canonical,
    )?;
    let _ = conn.prepare_cached("DELETE FROM analysis_fts_rowid WHERE asset_id = ?1")?.execute([old]);
    if let Some(r) = rid { fts_upsert_rowid(conn, canonical, r)?; }
    Ok(())
}

pub fn fts_delete_in_temp(conn: &Connection, temp_table: &str) -> Result<()> {
    anyhow::ensure!(matches!(temp_table, "_detach_assets" | "_clear_assets"), "invalid temp table");
    conn.execute(&format!("DELETE FROM fts_asset_search WHERE rowid IN (SELECT r.fts_rowid FROM analysis_fts_rowid r JOIN {temp_table} d ON d.asset_id = r.asset_id) AND asset_id IN (SELECT asset_id FROM {temp_table})"), [])?;
    let has_unmapped: bool = conn.query_row(&format!("SELECT EXISTS(SELECT 1 FROM {temp_table} d WHERE NOT EXISTS (SELECT 1 FROM analysis_fts_rowid r WHERE r.asset_id = d.asset_id))"), [], |r| r.get(0))?;
    if has_unmapped {
        conn.execute(&format!("DELETE FROM fts_asset_search WHERE asset_id IN (SELECT asset_id FROM {temp_table})"), [])?;
    }
    conn.execute(&format!("DELETE FROM analysis_fts_rowid WHERE asset_id IN (SELECT asset_id FROM {temp_table})"), [])?;
    Ok(())
}
