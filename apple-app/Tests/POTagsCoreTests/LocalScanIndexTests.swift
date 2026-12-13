import Darwin
import Foundation
import SQLite3
import Testing
@testable import POTagsCore

@Suite("Read-only local launch and scan identity")
struct LocalScanIndexTests {
    @Test("Cold UI launch reuses a complete index, retains offline rows and detects nested edits")
    func cachedLaunch() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let media = tmp.appendingPathComponent("media")
        let deep = media.appendingPathComponent("inner")
        try fm.createDirectory(at: deep, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let root = LocalScanIndex.canonical(media)
        let image = deep.appendingPathComponent("visible.jpg")
        try Data("synthetic".utf8).write(to: image)
        var conn: OpaquePointer?
        let rc = sqlite3_open(tmp.appendingPathComponent("potags.sqlite").path, &conn)
        try #require(rc == SQLITE_OK)
        let db = try #require(conn)
        defer { sqlite3_close(db) }
        func execute(_ sql: String) throws {
            let rc = sqlite3_exec(db, sql, nil, nil, nil)
            try #require(rc == SQLITE_OK)
        }
        func stamp(_ url: URL) -> (String, Int64) {
            var st = stat()
            _ = lstat(url.path, &st)
            let identity = "\(UInt64(truncatingIfNeeded: st.st_dev)):\(st.st_ino)"
            return (identity, Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec))
        }
        let r = stamp(root)
        let d = stamp(deep)
        let path = root.path.replacingOccurrences(of: "'", with: "''")
        try execute("""
            CREATE TABLE libraries(library_id, merge_state, is_primary, created_at);
            INSERT INTO libraries VALUES ('lib', 'active', 1, '2025');
            CREATE TABLE watch_roots(root_id, abs_path, library_id);
            INSERT INTO watch_roots VALUES ('r','\(path)','lib');
            CREATE TABLE scan_roots(root_id, identity);
            INSERT INTO scan_roots VALUES ('r','\(r.0)');
            CREATE TABLE scan_events(root_id, pending_flags, verified_at);
            INSERT INTO scan_events VALUES ('r',0,strftime('%s','now'));
            CREATE TABLE scan_directories(root_id, rel_path, identity, mtime_ns);
            INSERT INTO scan_directories VALUES ('r','','\(r.0)',\(r.1)), ('r','inner','\(d.0)',\(d.1));
            CREATE TABLE logical_assets(asset_id,media_kind,primary_filename,captured_at,imported_at,width,height,
                duration_ms,location_label,gps_lat,gps_lon,camera_make,camera_model,thumb_rel_path,
                is_favorite,rating,ai_provenance_kind,is_deleted,vault_state);
            INSERT INTO logical_assets VALUES('b3:fixture','photo','visible.jpg',NULL,'2025',100,100,NULL,NULL,
                NULL,NULL,NULL,NULL,'thumb.jpg',1,4,'unknown',0,'none');
            INSERT INTO logical_assets(asset_id, is_deleted, vault_state) VALUES ('hidden',0,'encrypted_vault');
            CREATE TABLE file_instances(asset_id, file_id, rel_path, role, mime_type, byte_size, hash_state, watch_root_id);
            INSERT INTO file_instances VALUES('b3:fixture','f1','inner/visible.jpg','primary','image/jpeg',9,'verified','r'),
                ('hidden','f2','hidden.jpg','primary','image/jpeg',4,'pending','r');
            """)
        let backend = LocalInteractiveBackend()
        let library = await backend.loadLocalDirectories(libraryName: "fixture", dbDir: tmp.path, rootPaths: [media.path])
        let items = try await backend.assetsList(AssetsListParams(libraryId: library.libraryId, limit: 10))
        #expect(items.items.map(\.assetId) == ["b3:fixture"])
        #expect(items.items.first?.rating == 4)
        #expect(items.items.first?.thumbRelPath == "thumb.jpg")

        let offline = tmp.appendingPathComponent("removed")
        try fm.moveItem(at: media, to: offline)
        let cached = LocalScanIndex.load(dbDir: tmp.path, root: root, rootId: "r", libraryId: "lib", maxItems: 8)
        #expect(cached?.first?.summary.isOnline == false)
        try fm.moveItem(at: offline, to: media)
        try Data("added".utf8).write(to: deep.appendingPathComponent("new.jpg"))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_650_000_000)], ofItemAtPath: deep.path)
        #expect(LocalScanIndex.load(dbDir: tmp.path, root: root, rootId: "r", libraryId: "lib", maxItems: 8) == nil)
    }

    @Test("Canonical aliases, hard links and directory cycles cannot double count a mount")
    func aliases() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = tmp.appendingPathComponent("source")
        let alias = tmp.appendingPathComponent("alias")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        try fm.createSymbolicLink(at: alias, withDestinationURL: root)
        try fm.createSymbolicLink(at: root.appendingPathComponent("loop"), withDestinationURL: root)
        let src = root.appendingPathComponent("photo.jpg")
        try Data("fake frame".utf8).write(to: src)
        try fm.linkItem(at: src, to: root.appendingPathComponent("hard.jpg"))
        let backend = LocalInteractiveBackend()
        let created = await backend.loadLocalDirectories(libraryName: "synthetic", dbDir: tmp.path, rootPaths: [alias.path, root.path])
        let reused = try await backend.libraryMountRoot(LibraryMountRootParams(libraryId: created.libraryId, absPath: root.path))
        #expect(created.watchRootIds == [reused.rootId])
        let items = try await backend.assetsList(AssetsListParams(libraryId: created.libraryId, limit: 10))
        #expect(items.items.count == 1)
        #expect(items.items.first?.hashState == .pending)
        #expect(try Data(contentsOf: src) == Data("fake frame".utf8))
    }
}
