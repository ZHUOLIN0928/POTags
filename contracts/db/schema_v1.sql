-- POTags v2 Core Database Schema (Contract v1.0)
-- 唯一事实源：所有 Rust 后端实现与迁移逻辑必须严格匹配本 DDL。
-- 设计原则：
--   1. logical_assets 与 file_instances 分离（原生支持 Live Photo / RAW+JPEG / .xmp）
--   2. origin_library_id 溯源字段贯穿核心表（支持无损可逆多库合并与解除合并）
--   3. asset_signals 统一扩展模型（支撑“识别多元化”：EXIF/OCR/C2PA/AI来源/语义/隐形水印/画质）
--   4. watch_roots + 离线缩略图支持外置盘断开后继续离线浏览与搜索
--   5. background_jobs 驱动闲时算力调度与前端左下角任务胶囊

PRAGMA foreign_keys = ON;
PRAGMA journal_mode = WAL;

CREATE TABLE IF NOT EXISTS schema_meta (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);

INSERT OR REPLACE INTO schema_meta (key, value) VALUES
    ('contract_version', '1.0.0'),
    ('schema_revision', '1');

-- 1. 资源库注册表（支持主库 + 可逆挂载的其他合并库）
CREATE TABLE IF NOT EXISTS libraries (
    library_id TEXT PRIMARY KEY,          -- UUID v4，资源库全局唯一标识
    name TEXT NOT NULL,
    is_primary INTEGER NOT NULL DEFAULT 0 CHECK (is_primary IN (0, 1)),
    merge_state TEXT NOT NULL DEFAULT 'active'
        CHECK (merge_state IN ('active', 'merged_attached', 'detached')),
    merged_at TEXT,                       -- ISO-8601 UTC
    detached_at TEXT,                     -- 解除合并时间，用于审计/重新挂载
    source_manifest_blake3 TEXT,          -- 导入/合并来源数据包校验值
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

-- 2. 挂载目录根（支持多本机/外置盘/U盘目录及跨设备重映射）
CREATE TABLE IF NOT EXISTS watch_roots (
    root_id TEXT PRIMARY KEY,             -- UUID v4
    library_id TEXT NOT NULL REFERENCES libraries(library_id) ON DELETE CASCADE,
    display_name TEXT NOT NULL,
    abs_path TEXT NOT NULL,               -- 当前设备的绝对路径（重映射时更新）
    volume_uuid TEXT,                     -- 磁盘卷标 UUID，用于自动识别重新插入的外置盘
    volume_name TEXT,
    is_online INTEGER NOT NULL DEFAULT 1 CHECK (is_online IN (0, 1)),
    auto_ingest_new INTEGER NOT NULL DEFAULT 1 CHECK (auto_ingest_new IN (0, 1)),
    last_scanned_at TEXT,
    last_seen_at TEXT,
    created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_watch_roots_library ON watch_roots(library_id);
CREATE INDEX IF NOT EXISTS idx_watch_roots_volume ON watch_roots(volume_uuid);

-- 3. 逻辑资产（面向 UI、相簿、搜索与 MCP 的最小逻辑单元）
CREATE TABLE IF NOT EXISTS logical_assets (
    asset_id TEXT PRIMARY KEY,            -- 确定性 ID：初扫为 temp:<quick_hash>，闲时晋升为 b3:<blake3_hex>
    origin_library_id TEXT NOT NULL REFERENCES libraries(library_id) ON DELETE RESTRICT,
    media_kind TEXT NOT NULL CHECK (media_kind IN ('photo', 'live_photo', 'video')),
    primary_filename TEXT NOT NULL,
    captured_at TEXT,                     -- 拍摄时间 ISO-8601
    imported_at TEXT NOT NULL,            -- 首次入库时间 ISO-8601
    width INTEGER,
    height INTEGER,
    duration_ms INTEGER,                  -- 视频或 Live Photo 片段时长
    orientation INTEGER NOT NULL DEFAULT 1,
    gps_lat REAL,
    gps_lon REAL,
    location_label TEXT,                  -- 可读地点标签（如 “上海 · 徐汇”）
    camera_make TEXT,
    camera_model TEXT,
    lens_model TEXT,
    thumb_rel_path TEXT,                  -- 库内离线缩略图相对路径（拔盘后仍可浏览）
    thumb_width INTEGER,
    thumb_height INTEGER,
    is_favorite INTEGER NOT NULL DEFAULT 0 CHECK (is_favorite IN (0, 1)),
    rating INTEGER NOT NULL DEFAULT 0 CHECK (rating BETWEEN 0 AND 5),
    ai_provenance_kind TEXT NOT NULL DEFAULT 'unknown'
        CHECK (ai_provenance_kind IN ('unknown', 'camera_original', 'ai_generated', 'ai_assisted', 'c2pa_verified')),
    vault_state TEXT NOT NULL DEFAULT 'none'
        CHECK (vault_state IN ('none', 'encrypted_vault')),
    safety_flags_json TEXT NOT NULL DEFAULT '{}', -- 预留：未来敏感内容标签，v1.0 默认空对象
    is_deleted INTEGER NOT NULL DEFAULT 0 CHECK (is_deleted IN (0, 1)),
    updated_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_assets_captured ON logical_assets(captured_at DESC);
CREATE INDEX IF NOT EXISTS idx_assets_origin_lib ON logical_assets(origin_library_id);
CREATE INDEX IF NOT EXISTS idx_assets_ai_prov ON logical_assets(ai_provenance_kind);
CREATE INDEX IF NOT EXISTS idx_assets_vault ON logical_assets(vault_state);

-- 3.1 资产 ID 历史映射表（支撑 temp_id -> b3:<hash> 晋升及多库合并去重溯源）
CREATE TABLE IF NOT EXISTS asset_id_aliases (
    old_asset_id TEXT PRIMARY KEY,
    canonical_asset_id TEXT NOT NULL REFERENCES logical_assets(asset_id) ON DELETE CASCADE,
    reason TEXT NOT NULL CHECK (reason IN ('blake3_promotion', 'library_merge_dedup')),
    created_at TEXT NOT NULL
);

-- 4. 物理文件实例（一个逻辑资产可绑定多个物理文件：主图/Live视频/RAW/XMP）
CREATE TABLE IF NOT EXISTS file_instances (
    file_id TEXT PRIMARY KEY,             -- UUID v4
    asset_id TEXT NOT NULL REFERENCES logical_assets(asset_id) ON DELETE CASCADE,
    watch_root_id TEXT NOT NULL REFERENCES watch_roots(root_id) ON DELETE CASCADE,
    rel_path TEXT NOT NULL,               -- 相对 watch_root 的统一正斜杠路径，便于 Mac/Windows 跨设备重映射
    role TEXT NOT NULL CHECK (role IN ('primary', 'live_video', 'raw', 'xmp_sidecar')),
    mime_type TEXT NOT NULL,
    byte_size INTEGER NOT NULL CHECK (byte_size >= 0),
    mtime_ns INTEGER NOT NULL,
    quick_hash TEXT NOT NULL,             -- 快速首尾采样指纹，用于秒级入库与重映射初筛
    blake3_hash TEXT,                     -- 闲时异步补算的全文件 BLAKE3 hex
    hash_state TEXT NOT NULL DEFAULT 'pending'
        CHECK (hash_state IN ('pending', 'verified', 'missing')),
    last_verified_at TEXT,
    created_at TEXT NOT NULL,
    UNIQUE(watch_root_id, rel_path)
);

CREATE INDEX IF NOT EXISTS idx_files_asset ON file_instances(asset_id);
CREATE INDEX IF NOT EXISTS idx_files_blake3 ON file_instances(blake3_hash);
CREATE INDEX IF NOT EXISTS idx_files_quick_hash ON file_instances(quick_hash);
CREATE INDEX IF NOT EXISTS idx_files_hash_state ON file_instances(hash_state);

-- 5. 识别多元化统一信号表（可扩展任意新识别器而不破坏主表）
CREATE TABLE IF NOT EXISTS asset_signals (
    signal_id TEXT PRIMARY KEY,           -- UUID v4
    asset_id TEXT NOT NULL REFERENCES logical_assets(asset_id) ON DELETE CASCADE,
    signal_type TEXT NOT NULL CHECK (signal_type IN (
        'exif_extended',
        'ocr_text',
        'ai_provenance',
        'c2pa_manifest',
        'quality_score',
        'aesthetic_score',
        'semantic_embedding',
        'phash',
        'watermark_hidden',
        'face_summary'
    )),
    extractor_name TEXT NOT NULL,         -- 如 apple_vision_ocr / potags_c2pa_rust / siglip2_coreml
    extractor_version TEXT NOT NULL,
    confidence REAL CHECK (confidence IS NULL OR (confidence >= 0.0 AND confidence <= 1.0)),
    text_summary TEXT,                    -- 面向全文搜索与 UI 摘要展示的纯文本
    payload_json TEXT NOT NULL,           -- 结构化多维详情 JSON
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    UNIQUE(asset_id, signal_type, extractor_name)
);

CREATE INDEX IF NOT EXISTS idx_signals_asset ON asset_signals(asset_id);
CREATE INDEX IF NOT EXISTS idx_signals_type ON asset_signals(signal_type);

-- 6. 相簿（区分智能分类相簿与手动相簿，保留 origin_library_id 支持无损拆库）
CREATE TABLE IF NOT EXISTS albums (
    album_id TEXT PRIMARY KEY,
    origin_library_id TEXT NOT NULL REFERENCES libraries(library_id) ON DELETE CASCADE,
    title TEXT NOT NULL,
    album_kind TEXT NOT NULL CHECK (album_kind IN ('smart_category', 'user_manual', 'storyboard_reserved')),
    rule_json TEXT,                       -- smart_category 的过滤规则 JSON
    cover_asset_id TEXT REFERENCES logical_assets(asset_id) ON DELETE SET NULL,
    sort_order INTEGER NOT NULL DEFAULT 0,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS album_assets (
    album_id TEXT NOT NULL REFERENCES albums(album_id) ON DELETE CASCADE,
    asset_id TEXT NOT NULL REFERENCES logical_assets(asset_id) ON DELETE CASCADE,
    origin_library_id TEXT NOT NULL REFERENCES libraries(library_id) ON DELETE CASCADE,
    added_at TEXT NOT NULL,
    sort_order INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (album_id, asset_id)
);

CREATE INDEX IF NOT EXISTS idx_album_assets_asset ON album_assets(asset_id);

-- 7. 后台与闲时算力任务队列表（直接驱动左下角任务状态胶囊与详情面板）
CREATE TABLE IF NOT EXISTS background_jobs (
    job_id TEXT PRIMARY KEY,
    library_id TEXT NOT NULL REFERENCES libraries(library_id) ON DELETE CASCADE,
    job_type TEXT NOT NULL CHECK (job_type IN (
        'quick_scan',
        'blake3_hash',
        'thumbnail_gen',
        'ocr_extract',
        'ai_provenance',
        'semantic_embed',
        'xmp_sync',
        'export_bundle',
        'remap_import'
    )),
    title TEXT NOT NULL,
    status TEXT NOT NULL CHECK (status IN ('queued', 'running', 'paused', 'completed', 'failed', 'cancelled')),
    schedule_policy TEXT NOT NULL DEFAULT 'auto'
        CHECK (schedule_policy IN ('idle_only', 'auto', 'immediate')),
    total_items INTEGER NOT NULL DEFAULT 0 CHECK (total_items >= 0),
    processed_items INTEGER NOT NULL DEFAULT 0 CHECK (processed_items >= 0),
    failed_items INTEGER NOT NULL DEFAULT 0 CHECK (failed_items >= 0),
    current_item_label TEXT,
    error_message TEXT,
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_jobs_status ON background_jobs(status);

-- 8. 导出与云盘加密归档记录表
CREATE TABLE IF NOT EXISTS export_manifests (
    export_id TEXT PRIMARY KEY,
    library_id TEXT NOT NULL REFERENCES libraries(library_id) ON DELETE CASCADE,
    mode TEXT NOT NULL CHECK (mode IN (
        'files_only',
        'embed_metadata',
        'bundle_with_index',
        'encrypted_archive'
    )),
    target_path TEXT NOT NULL,
    cipher_suite TEXT,                    -- 例如 xchacha20-poly1305 / aes-256-gcm
    kdf_params_json TEXT,                 -- Argon2id 参数（仅存盐与参数，严禁存明文密码）
    asset_count INTEGER NOT NULL CHECK (asset_count >= 0),
    manifest_blake3 TEXT,
    created_at TEXT NOT NULL
);

-- 9. FTS5 全文联合检索索引（文件名 / OCR / 地点 / AI 来源 / 标签秒级搜索）
CREATE VIRTUAL TABLE IF NOT EXISTS fts_asset_search USING fts5(
    asset_id UNINDEXED,
    primary_filename,
    location_label,
    ocr_text,
    ai_provenance_text,
    tags_text,
    tokenize = 'unicode61'
);

-- Optional clock-alignment extension. Rows follow temp -> BLAKE3 promotions.
-- The body token is derived per library; never keep or return a raw serial.
CREATE TABLE IF NOT EXISTS clock_camera_bodies (
    asset_id TEXT PRIMARY KEY REFERENCES logical_assets(asset_id) ON UPDATE CASCADE ON DELETE CASCADE,
    body_token TEXT NOT NULL
);
-- Only active corrections live here. The catalog uses corrected time everywhere;
-- original timestamp text (including offset/precision) is kept verbatim for undo.
CREATE TABLE IF NOT EXISTS clock_adjustments (
    asset_id TEXT PRIMARY KEY REFERENCES logical_assets(asset_id) ON UPDATE CASCADE ON DELETE CASCADE,
    library_id TEXT NOT NULL REFERENCES libraries(library_id) ON DELETE CASCADE,
    batch_id TEXT NOT NULL,
    batch_size INTEGER NOT NULL CHECK(batch_size > 0),
    original_at TEXT NOT NULL,
    corrected_at TEXT NOT NULL,
    offset_ms INTEGER NOT NULL,
    created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_clock_batch ON clock_adjustments(library_id, batch_id);
-- UTC instants rather than lexicographic offsets; preserve the page-first query plan.
CREATE INDEX IF NOT EXISTS idx_clock_instant ON logical_assets(
    origin_library_id, is_deleted, vault_state,
    -- Exclude legacy placeholders such as 'now' before calling a date function.
    CASE WHEN COALESCE(captured_at, imported_at) GLOB '[0-9][0-9][0-9][0-9]*' THEN
    julianday(replace(substr(COALESCE(captured_at, imported_at), 1, 10), ':', '-')
        || replace(substr(COALESCE(captured_at, imported_at), 11), ' ', 'T')) END DESC,
    asset_id DESC
);

-- 原片续导：不引用可晋升/重映射的资产主键，按快照和别名链重新确认身份。
CREATE TABLE IF NOT EXISTS resumable_exports (
    export_id TEXT PRIMARY KEY,
    library_id TEXT NOT NULL REFERENCES libraries(library_id) ON DELETE CASCADE,
    target_path TEXT NOT NULL,
    target_identity TEXT NOT NULL,
    created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_resumable_exports_library ON resumable_exports(library_id, created_at);

CREATE TABLE IF NOT EXISTS resumable_export_items (
    export_id TEXT NOT NULL REFERENCES resumable_exports(export_id) ON DELETE CASCADE,
    asset_id TEXT NOT NULL,
    snapshot_json TEXT NOT NULL,
    state TEXT NOT NULL DEFAULT 'pending'
        CHECK (state IN ('pending', 'offline', 'changed', 'conflict', 'failed', 'done')),
    PRIMARY KEY(export_id, asset_id)
);
