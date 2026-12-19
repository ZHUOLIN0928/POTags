import Darwin
import Foundation
import SQLite3

/// Fast path for the local-folder UI before its daemon connects. Uses the
/// daemon's *existing* read-only index, not another cache of private metadata.
enum LocalScanIndex {
    typealias Item = LocalMediaScanner.ScannedAsset

    static func canonical(_ root: URL) -> URL {
        guard let resolved = realpath(root.path, nil) else { return root.standardizedFileURL }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    private static func string(_ stmt: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_text(stmt, column).map { String(cString: $0) }
    }

    private static func statement(_ db: OpaquePointer, _ sql: String, _ key: String) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        guard sqlite3_bind_text(stmt, 1, key, -1, copy) == SQLITE_OK else {
            sqlite3_finalize(stmt)
            return nil
        }
        return stmt
    }

    private static func valid(_ relative: String) -> Bool {
        !relative.hasPrefix("/") && !relative.split(separator: "/").contains("..")
    }

    // Compare POSIX nanoseconds, not a Date round-trip, which loses precision.
    private static func unchanged(_ db: OpaquePointer, root: URL, id: String) -> Bool {
        let sql = "SELECT rel_path, identity, mtime_ns FROM scan_directories WHERE root_id=?1 ORDER BY rel_path"
        guard let stmt = statement(db, sql, id) else { return false }
        defer { sqlite3_finalize(stmt) }
        var foundRoot = false
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { return foundRoot }
            guard rc == SQLITE_ROW, let rel = string(stmt, 0), valid(rel) else { return false }
            // Keep the Swift package reader for .pvt rather than losing its pairing.
            if rel.lowercased().hasSuffix(".pvt") { return false }
            let url = rel.isEmpty ? root : root.appendingPathComponent(rel, isDirectory: true)
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return false }
            let ns = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
            let key = "\(UInt64(truncatingIfNeeded: info.st_dev)):\(info.st_ino)"
            guard string(stmt, 1) == key, ns != 0, ns == sqlite3_column_int64(stmt, 2) else { return false }
            if rel.isEmpty { foundRoot = true }
        }
    }

    static func load(
        dbDir: String, root: URL, rootId: String, libraryId: String, maxItems: Int
    ) -> [Item]? {
        let path = POTagsDaemonPaths.databaseFilePath(forDbDir: dbDir)
        guard !path.isEmpty, FileManager.default.fileExists(atPath: path) else { return nil }
        var conn: OpaquePointer?
        guard sqlite3_open_v2(path, &conn, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let db = conn else {
            if let conn { sqlite3_close(conn) }
            return nil
        }
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }

        let sql = """
            SELECT r.root_id, s.identity, e.pending_flags, e.verified_at FROM watch_roots r
            JOIN scan_roots s USING(root_id) LEFT JOIN scan_events e USING(root_id)
            WHERE r.abs_path=?1 AND r.library_id=(
              SELECT library_id FROM libraries WHERE merge_state='active'
              ORDER BY is_primary DESC, created_at ASC LIMIT 1)
            """
        guard let stmt = statement(db, sql, root.path) else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let id = string(stmt, 0),
              let binding = string(stmt, 1) else { return nil }
        var info = stat()
        var online = lstat(root.path, &info) == 0 && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
        if online {
            if binding.hasPrefix("volume:") {
                let uuid = try? root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
                online = binding == "volume:\(uuid ?? ""):\(info.st_ino)"
            } else if binding.hasPrefix("volpath:") {
                let uuid = try? root.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
                online = uuid.map { !$0.isEmpty && binding.hasPrefix("volpath:\($0):") } ?? false
            } else if binding.hasPrefix("volatile:") {
                online = true
            } else {
                online = binding == "\(UInt64(truncatingIfNeeded: info.st_dev)):\(info.st_ino)"
            }
        }
        if online {
            let age = Int64(Date().timeIntervalSince1970) - sqlite3_column_int64(stmt, 3)
            guard (0..<86_400).contains(age), sqlite3_column_int(stmt, 2) == 0,
                  unchanged(db, root: root, id: id) else { return nil }
        }
        return rows(db, id: id, root: root, online: online, rootId: rootId, libraryId: libraryId, limit: maxItems)
    }

    private static func rows(
        _ db: OpaquePointer, id: String, root: URL, online: Bool, rootId: String, libraryId: String, limit: Int
    ) -> [Item]? {
        let sql = """
            SELECT a.asset_id, a.media_kind, a.primary_filename, a.captured_at, a.imported_at,
                   a.width, a.height, a.duration_ms, a.location_label, a.gps_lat, a.gps_lon,
                   a.camera_make, a.camera_model, a.thumb_rel_path, a.is_favorite, a.rating,
                   a.ai_provenance_kind, f.file_id, f.rel_path, f.role, f.mime_type, f.byte_size, f.hash_state
            FROM file_instances f JOIN logical_assets a USING(asset_id)
            WHERE f.watch_root_id=?1 AND a.is_deleted=0 AND a.vault_state='none'
            ORDER BY a.asset_id, f.role='primary' DESC, f.hash_state='missing', f.rel_path
            """
        guard let stmt = statement(db, sql, id) else { return nil }
        defer { sqlite3_finalize(stmt) }
        func text(_ index: Int32) -> String? { string(stmt, index) }
        func number(_ index: Int32) -> Int? {
            sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, index))
        }
        func real(_ index: Int32) -> Double? {
            sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, index)
        }
        var result: [Item] = []
        var summary: AssetSummary?
        var primary = ""
        var live: String?
        func flush() {
            guard let summary else { return }
            result.append(Item(summary: summary, primaryAbsPath: primary, liveVideoAbsPath: live, rootId: rootId))
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { flush(); break }
            guard rc == SQLITE_ROW, let assetId = text(0), let mediaKind = MediaKind(rawValue: text(1) ?? ""),
                  let rel = text(18), !rel.isEmpty, valid(rel), let role = FileRole(rawValue: text(19) ?? ""),
                  let state = HashState(rawValue: text(22) ?? "") else { return nil }
            let path = root.appendingPathComponent(rel).path
            let available = online && state != .missing
            if summary?.assetId != assetId {
                flush()
                if result.count >= limit { break }
                summary = nil
                live = nil
                guard role == .primary else { continue }
                primary = path
                summary = AssetSummary(
                    assetId: assetId, originLibraryId: libraryId, mediaKind: mediaKind,
                    primaryFilename: text(2) ?? "", capturedAt: text(3), importedAt: text(4) ?? "",
                    width: number(5), height: number(6), durationMs: number(7), locationLabel: text(8),
                    gpsLatitude: real(9), gpsLongitude: real(10), cameraMake: text(11), cameraModel: text(12),
                    thumbRelPath: text(13), isFavorite: number(14) == 1, rating: number(15) ?? 0,
                    isOnline: available, hashState: state,
                    aiProvenanceKind: AIProvenanceKind(rawValue: text(16) ?? "") ?? .unknown, files: []
                )
            }
            if role == .liveVideo, available { live = path }
            summary?.files?.append(FileInstance(
                fileId: text(17) ?? "", relPath: rel, role: role, mimeType: text(20) ?? "",
                byteSize: sqlite3_column_int64(stmt, 21), hashState: state, rootId: rootId, rootAbsPath: root.path,
                absPath: available ? path : nil, isOnline: available
            ))
        }
        return result.sorted { ($0.summary.capturedAt ?? $0.summary.importedAt) > ($1.summary.capturedAt ?? $1.summary.importedAt) }
    }
}
