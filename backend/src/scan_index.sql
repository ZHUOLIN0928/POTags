-- Local-only rebuildable state. Never export device numbers, stream cursors or
-- directory snapshots in a portable .potags index. No writes to media roots.
CREATE TABLE IF NOT EXISTS scan_roots (
    root_id TEXT PRIMARY KEY REFERENCES watch_roots(root_id) ON DELETE CASCADE,
    library_id TEXT NOT NULL REFERENCES libraries(library_id) ON DELETE CASCADE,
    identity TEXT NOT NULL,
    UNIQUE (library_id, identity)
);
CREATE TABLE IF NOT EXISTS scan_directories (
    root_id TEXT NOT NULL REFERENCES watch_roots(root_id) ON DELETE CASCADE,
    rel_path TEXT NOT NULL, -- empty string is the root itself
    identity TEXT NOT NULL,
    mtime_ns INTEGER NOT NULL,
    PRIMARY KEY(root_id, rel_path)
) WITHOUT ROWID;

-- Coalesced FSEvents journal: one checkpoint with pending flags per root.
-- Applied cursors are only advanced together with a complete snapshot.
CREATE TABLE IF NOT EXISTS scan_events (
    root_id TEXT PRIMARY KEY REFERENCES watch_roots(root_id) ON DELETE CASCADE,
    stream_uuid TEXT NOT NULL,
    event_id INTEGER NOT NULL,
    pending_flags INTEGER NOT NULL DEFAULT 0,
    verified_at INTEGER NOT NULL
);

-- One active physical instance per library. Content-identical *copies* remain
-- distinct file_instances, sharing a logical asset as before.
CREATE TABLE IF NOT EXISTS scan_files (
    library_id TEXT NOT NULL REFERENCES libraries(library_id) ON DELETE CASCADE,
    identity TEXT NOT NULL,
    file_id TEXT NOT NULL UNIQUE REFERENCES file_instances(file_id) ON DELETE CASCADE,
    PRIMARY KEY(library_id, identity)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS scan_aliases (
    root_id TEXT NOT NULL REFERENCES watch_roots(root_id) ON DELETE CASCADE,
    rel_path TEXT NOT NULL,
    file_id TEXT NOT NULL REFERENCES scan_files(file_id) ON DELETE CASCADE,
    PRIMARY KEY(root_id, rel_path)
) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS idx_scan_aliases_owner ON scan_aliases(file_id);

CREATE TRIGGER IF NOT EXISTS scan_forget_missing
AFTER UPDATE OF hash_state ON file_instances WHEN NEW.hash_state = 'missing'
BEGIN
    DELETE FROM scan_events WHERE root_id IN (SELECT root_id FROM scan_aliases WHERE file_id = NEW.file_id);
    DELETE FROM scan_files WHERE file_id = NEW.file_id;
    DELETE FROM scan_events WHERE root_id = NEW.watch_root_id;
END;
CREATE TRIGGER IF NOT EXISTS scan_forget_remapped
AFTER UPDATE OF abs_path ON watch_roots WHEN OLD.abs_path != NEW.abs_path
BEGIN
    DELETE FROM scan_roots WHERE root_id = NEW.root_id;
    DELETE FROM scan_directories WHERE root_id = NEW.root_id;
    DELETE FROM scan_events WHERE root_id = NEW.root_id;
    DELETE FROM scan_aliases WHERE root_id = NEW.root_id;
    DELETE FROM scan_files WHERE file_id IN (SELECT file_id FROM file_instances WHERE watch_root_id = NEW.root_id);
END;
