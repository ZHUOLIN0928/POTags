-- Daemon-local history. A missing row, a no-op or a later write is never undone.
CREATE TABLE IF NOT EXISTS manual_batches (
    seq INTEGER PRIMARY KEY,
    batch_id TEXT NOT NULL UNIQUE,
    library_id TEXT NOT NULL REFERENCES libraries(library_id) ON DELETE CASCADE,
    tag TEXT, -- NULL = rating. Tag polarity: -1 rejected, 0 absent, 1 added.
    after_value INTEGER NOT NULL,
    created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_manual_batches_library ON manual_batches(library_id,seq);
CREATE TABLE IF NOT EXISTS manual_changes (
    batch_id TEXT NOT NULL REFERENCES manual_batches(batch_id) ON DELETE CASCADE,
    asset_id TEXT NOT NULL REFERENCES logical_assets(asset_id) ON UPDATE CASCADE ON DELETE CASCADE,
    before_value INTEGER NOT NULL,
    superseded INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY(batch_id,asset_id)
);
CREATE INDEX IF NOT EXISTS idx_manual_changes_asset ON manual_changes(asset_id);

-- Compare with the post-edit value as well as tracking intervening writes (A→B→A).
-- These triggers also cover individual edits from other daemon clients.
CREATE TRIGGER IF NOT EXISTS manual_rating_changed AFTER UPDATE OF rating ON logical_assets
BEGIN
    UPDATE manual_changes SET superseded=1 WHERE asset_id=NEW.asset_id
        AND EXISTS (SELECT 1 FROM manual_batches b WHERE b.batch_id=manual_changes.batch_id AND b.tag IS NULL);
END;
CREATE TRIGGER IF NOT EXISTS manual_tag_written AFTER INSERT ON analysis_user_tags
BEGIN
    UPDATE manual_changes SET superseded=1 WHERE asset_id=NEW.asset_id
        AND EXISTS (SELECT 1 FROM manual_batches b WHERE b.batch_id=manual_changes.batch_id AND b.tag=NEW.tag);
END;
CREATE TRIGGER IF NOT EXISTS manual_tag_removed AFTER DELETE ON analysis_user_tags
BEGIN
    UPDATE manual_changes SET superseded=1 WHERE asset_id=OLD.asset_id
        AND EXISTS (SELECT 1 FROM manual_batches b WHERE b.batch_id=manual_changes.batch_id AND b.tag=OLD.tag);
END;
CREATE TRIGGER IF NOT EXISTS manual_tag_changed AFTER UPDATE OF tag,polarity,source,note ON analysis_user_tags
BEGIN
    UPDATE manual_changes SET superseded=1 WHERE asset_id=OLD.asset_id
        AND EXISTS (SELECT 1 FROM manual_batches b WHERE b.batch_id=manual_changes.batch_id AND b.tag=OLD.tag);
END;
CREATE TRIGGER IF NOT EXISTS manual_asset_hidden AFTER UPDATE OF vault_state,is_deleted ON logical_assets
WHEN NEW.vault_state!='none' OR NEW.is_deleted!=0
BEGIN
    DELETE FROM manual_changes WHERE asset_id=NEW.asset_id;
END;
