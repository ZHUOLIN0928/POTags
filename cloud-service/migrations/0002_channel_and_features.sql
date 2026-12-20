ALTER TABLE telemetry_reports ADD COLUMN channel TEXT NOT NULL DEFAULT 'stable';
ALTER TABLE telemetry_reports ADD COLUMN feature_counts_json TEXT NOT NULL DEFAULT '{}';
ALTER TABLE releases ADD COLUMN channel TEXT NOT NULL DEFAULT 'stable';
CREATE INDEX IF NOT EXISTS idx_releases_channel_pub ON releases(active, channel, published_at DESC);
