-- POTags Cloud D1 Schema (Privacy-First Telemetry + Announcements + Signed Releases)
-- Strictly zero PII: no paths, filenames, library names, GPS, OCR text, or personal data.

CREATE TABLE IF NOT EXISTS telemetry_reports (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    received_at TEXT NOT NULL,
    install_id TEXT NOT NULL,
    app_version TEXT NOT NULL,
    os_version TEXT NOT NULL,
    arch TEXT NOT NULL,
    chip_tier TEXT NOT NULL,
    ram_gb INTEGER NOT NULL DEFAULT 0,
    library_bucket TEXT NOT NULL,
    event_type TEXT NOT NULL,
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
    error_codes_json TEXT NOT NULL DEFAULT '{}'
);

CREATE INDEX IF NOT EXISTS idx_telemetry_received_at ON telemetry_reports(received_at DESC);
CREATE INDEX IF NOT EXISTS idx_telemetry_install_time ON telemetry_reports(install_id, received_at DESC);
CREATE INDEX IF NOT EXISTS idx_telemetry_version ON telemetry_reports(app_version, received_at DESC);

CREATE TABLE IF NOT EXISTS announcements (
    id TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    body TEXT NOT NULL,
    severity TEXT NOT NULL DEFAULT 'info',
    min_version TEXT,
    max_version TEXT,
    action_label TEXT,
    action_url TEXT,
    dismissible INTEGER NOT NULL DEFAULT 1,
    active INTEGER NOT NULL DEFAULT 1,
    expires_at TEXT,
    created_at TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_announcements_active ON announcements(active, created_at DESC);

CREATE TABLE IF NOT EXISTS releases (
    version TEXT PRIMARY KEY,
    build TEXT NOT NULL DEFAULT '',
    tag TEXT NOT NULL,
    published_at TEXT NOT NULL,
    notes TEXT NOT NULL DEFAULT '',
    download_url TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    byte_size INTEGER NOT NULL DEFAULT 0,
    ed25519_sig TEXT NOT NULL,
    min_macos TEXT NOT NULL DEFAULT '15.0',
    active INTEGER NOT NULL DEFAULT 1
);

CREATE INDEX IF NOT EXISTS idx_releases_active_pub ON releases(active, published_at DESC);
