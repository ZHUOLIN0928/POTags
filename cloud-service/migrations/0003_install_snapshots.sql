-- Per-install latest state snapshot for O(1)-per-install dashboard aggregation and heartbeat deduplication.

CREATE TABLE IF NOT EXISTS install_snapshots (
    install_id TEXT PRIMARY KEY,
    app_version TEXT NOT NULL,
    chip_tier TEXT NOT NULL,
    channel TEXT NOT NULL DEFAULT 'stable',
    total_assets INTEGER NOT NULL DEFAULT 0,
    ocr_done INTEGER NOT NULL DEFAULT 0,
    ocr_failed INTEGER NOT NULL DEFAULT 0,
    siglip_done INTEGER NOT NULL DEFAULT 0,
    siglip_failed INTEGER NOT NULL DEFAULT 0,
    face_done INTEGER NOT NULL DEFAULT 0,
    face_failed INTEGER NOT NULL DEFAULT 0,
    video_done INTEGER NOT NULL DEFAULT 0,
    video_failed INTEGER NOT NULL DEFAULT 0,
    thumb_done INTEGER NOT NULL DEFAULT 0,
    thumb_failed INTEGER NOT NULL DEFAULT 0,
    coreml_circuit_trips INTEGER NOT NULL DEFAULT 0,
    error_codes_json TEXT NOT NULL DEFAULT '{}',
    features_json TEXT NOT NULL DEFAULT '{}',
    first_seen_at TEXT NOT NULL,
    last_seen_at TEXT NOT NULL,
    report_count INTEGER NOT NULL DEFAULT 1
);

CREATE INDEX IF NOT EXISTS idx_install_snapshots_last_seen_at ON install_snapshots(last_seen_at DESC);
CREATE INDEX IF NOT EXISTS idx_install_snapshots_channel ON install_snapshots(channel);
