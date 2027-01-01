import Foundation
import CryptoKit
import SQLite3

// MARK: - Deterministic Per-Library Daemon Paths (Safe Under 104-Byte macOS Unix Socket Limit)

public enum POTagsDaemonPaths {
    public static func standardizeDirectory(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
    }

    public static func standardizeFile(_ rawPath: String) -> String {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    /// 独立库数据库文件：`<dbDir>/potags.sqlite`
    public static func databaseFilePath(forDbDir dbDir: String) -> String {
        let std = standardizeDirectory(dbDir)
        guard !std.isEmpty else { return "" }
        return URL(fileURLWithPath: std, isDirectory: true).appendingPathComponent("potags.sqlite").path
    }

    /// 独立库守护进程日志：`<dbDir>/potagsd.log`
    public static func logFilePath(forDbDir dbDir: String) -> String {
        let std = standardizeDirectory(dbDir)
        guard !std.isEmpty else { return "" }
        return URL(fileURLWithPath: std, isDirectory: true).appendingPathComponent("potagsd.log").path
    }

    /// 独立库 Unix Domain Socket：`/tmp/potagsd-<8位哈希>.sock`（固定 25 字节，绝不超过 macOS 104 字节限制）
    public static func socketPath(forDbDir dbDir: String) -> String {
        let std = standardizeDirectory(dbDir)
        let digest = SHA256.hash(data: Data(std.utf8))
        let hex8 = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return "/tmp/potagsd-\(hex8).sock"
    }
}

// MARK: - Library Health Status & Persistent Known Library Registry

public enum LibraryHealthStatus: Equatable, Sendable {
    case healthy
    case volumeOffline(volumeName: String)
    case directoryMissing
    case databaseMissing

    public var isHealthy: Bool {
        if case .healthy = self { return true }
        return false
    }

    public var badgeTitle: String {
        switch self {
        case .healthy: return "正常"
        case .volumeOffline(let vol): return "外置盘「\(vol)」未接入"
        case .directoryMissing: return "目录不存在"
        case .databaseMissing: return "缺少 potags.sqlite"
        }
    }

    public var detailMessage: String {
        switch self {
        case .healthy:
            return "数据库与目录状态正常，可直接切换打开。"
        case .volumeOffline(let vol):
            return "外置卷「\(vol)」当前未挂载。请重新接入外置盘，或切换到其它资源库。"
        case .directoryMissing:
            return "该资源库目录已被移动或删除。你可以新建资源库、重新打开现有目录或从清单移除此项。"
        case .databaseMissing:
            return "目录存在但未找到 potags.sqlite（可能已被清空）。你可以新建初始化或选择其它已有库目录。"
        }
    }
}

public struct KnownLibraryRecord: Codable, Identifiable, Hashable, Sendable {
    public static let defaultIconSymbol = "books.vertical"

    public static let iconChoices: [(symbol: String, label: String)] = [
        ("books.vertical", "图库"),
        ("photo.on.rectangle.angled", "照片"),
        ("camera.aperture", "摄影"),
        ("film.stack", "影像"),
        ("sparkles", "精选"),
        ("star", "收藏"),
        ("heart", "挚爱"),
        ("folder", "文件夹"),
        ("externaldrive", "外置盘"),
        ("mountain.2", "风景"),
        ("person.2", "人物"),
        ("airplane", "旅行"),
        ("pawprint", "宠物"),
        ("music.note", "音乐"),
        ("gamecontroller", "游戏"),
        ("book.closed", "书册"),
        ("briefcase", "工作"),
        ("house", "家庭"),
        ("globe.asia.australia", "世界"),
        ("archivebox", "归档")
    ]

    public let id: String
    public var name: String
    public var dbDir: String
    public var lastOpenedAt: Date
    public var cachedRootPaths: [String]
    public var cachedAssetCount: Int
    public var bookmarkData: Data?
    public var iconSymbol: String?

    public init(
        id: String? = nil,
        name: String,
        dbDir: String,
        lastOpenedAt: Date = Date(),
        cachedRootPaths: [String] = [],
        cachedAssetCount: Int = 0,
        bookmarkData: Data? = nil,
        iconSymbol: String? = nil
    ) {
        let std = POTagsDaemonPaths.standardizeDirectory(dbDir)
        self.id = id ?? std
        self.name = name
        self.dbDir = std
        self.lastOpenedAt = lastOpenedAt
        self.cachedRootPaths = cachedRootPaths
        self.cachedAssetCount = cachedAssetCount
        self.bookmarkData = bookmarkData
        self.iconSymbol = iconSymbol
    }

    public var resolvedIconSymbol: String {
        let trimmed = iconSymbol?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? Self.defaultIconSymbol : trimmed
    }

    public var databaseFilePath: String {
        POTagsDaemonPaths.databaseFilePath(forDbDir: dbDir)
    }

    public var socketPath: String {
        POTagsDaemonPaths.socketPath(forDbDir: dbDir)
    }

    public var logFilePath: String {
        POTagsDaemonPaths.logFilePath(forDbDir: dbDir)
    }
}

public struct InspectedSQLiteLibrary: Equatable, Sendable {
    public let libraryId: String
    public let name: String
    public let assetCount: Int
    public let roots: [WatchRootInfo]

    public init(libraryId: String, name: String, assetCount: Int, roots: [WatchRootInfo]) {
        self.libraryId = libraryId
        self.name = name
        self.assetCount = assetCount
        self.roots = roots
    }
}

// MARK: - Disk Health Checker & Read-Only SQLite Library Inspector

public enum LibraryDirectoryInspector {
    /// 校验资源库目录与 `potags.sqlite` 在磁盘上的真实状态（外置盘拔盘 vs 目录被删 vs 缺库文件）
    public static func evaluateHealth(forDbDir rawDbDir: String) -> LibraryHealthStatus {
        let std = POTagsDaemonPaths.standardizeDirectory(rawDbDir)
        guard !std.isEmpty else { return .directoryMissing }

        let fm = FileManager.default
        if std.hasPrefix("/Volumes/") {
            let comps = std.split(separator: "/", omittingEmptySubsequences: true)
            if comps.count >= 2 {
                let volName = String(comps[1])
                let volMount = "/Volumes/\(volName)"
                var isVolDir: ObjCBool = false
                if !fm.fileExists(atPath: volMount, isDirectory: &isVolDir) || !isVolDir.boolValue {
                    return .volumeOffline(volumeName: volName)
                }
            }
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: std, isDirectory: &isDir), isDir.boolValue else {
            return .directoryMissing
        }

        let dbPath = POTagsDaemonPaths.databaseFilePath(forDbDir: std)
        guard fm.fileExists(atPath: dbPath) else {
            return .databaseMissing
        }
        return .healthy
    }

    /// 只读探测任意磁盘目录中的 `potags.sqlite`（供资源库管理器在不杀当前 `potagsd` 的情况下预览其它库的目录与统计）
    public static func inspectReadOnly(dbDir rawDbDir: String) -> InspectedSQLiteLibrary? {
        let dbPath = POTagsDaemonPaths.databaseFilePath(forDbDir: rawDbDir)
        guard FileManager.default.fileExists(atPath: dbPath) else { return nil }

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbPath, &db, flags, nil) == SQLITE_OK, let conn = db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(conn) }

        var libId: String?
        var libName = URL(fileURLWithPath: rawDbDir).lastPathComponent
        var assetCount = 0

        let libSql = """
            SELECT l.library_id, l.name,
                   (SELECT COUNT(*) FROM logical_assets a
                    WHERE a.origin_library_id = l.library_id AND a.is_deleted = 0 AND a.vault_state = 'none')
            FROM libraries l
            WHERE l.merge_state = 'active'
            ORDER BY l.is_primary DESC, l.created_at ASC
            LIMIT 1
            """
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(conn, libSql, -1, &stmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(stmt) }
            if sqlite3_step(stmt) == SQLITE_ROW {
                if let c0 = sqlite3_column_text(stmt, 0) { libId = String(cString: c0) }
                if let c1 = sqlite3_column_text(stmt, 1) { libName = String(cString: c1) }
                assetCount = Int(sqlite3_column_int64(stmt, 2))
            }
        }
        guard let resolvedLibId = libId, !resolvedLibId.isEmpty else { return nil }

        var roots: [WatchRootInfo] = []
        let rootSql = """
            SELECT r.root_id, r.library_id, r.display_name, r.abs_path, r.auto_ingest_new,
                   (SELECT COUNT(DISTINCT f.asset_id)
                    FROM file_instances f
                    JOIN logical_assets a ON a.asset_id = f.asset_id
                    WHERE f.watch_root_id = r.root_id AND a.is_deleted = 0 AND a.vault_state = 'none')
            FROM watch_roots r
            WHERE r.library_id = ?1
            ORDER BY r.created_at ASC
            """
        var rootStmt: OpaquePointer?
        if sqlite3_prepare_v2(conn, rootSql, -1, &rootStmt, nil) == SQLITE_OK {
            defer { sqlite3_finalize(rootStmt) }
            sqlite3_bind_text(rootStmt, 1, resolvedLibId, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            while sqlite3_step(rootStmt) == SQLITE_ROW {
                let rid = sqlite3_column_text(rootStmt, 0).map { String(cString: $0) } ?? ""
                let oid = sqlite3_column_text(rootStmt, 1).map { String(cString: $0) } ?? resolvedLibId
                let display = sqlite3_column_text(rootStmt, 2).map { String(cString: $0) } ?? ""
                let absPath = sqlite3_column_text(rootStmt, 3).map { String(cString: $0) } ?? ""
                let autoIngest = sqlite3_column_int64(rootStmt, 4) != 0
                let count = Int(sqlite3_column_int64(rootStmt, 5))
                var isDir: ObjCBool = false
                let online = !absPath.isEmpty && FileManager.default.fileExists(atPath: absPath, isDirectory: &isDir) && isDir.boolValue
                roots.append(WatchRootInfo(
                    rootId: rid,
                    originLibraryId: oid,
                    displayName: display.isEmpty ? URL(fileURLWithPath: absPath).lastPathComponent : display,
                    absPath: absPath,
                    isOnline: online,
                    assetCount: count,
                    autoIngestNew: autoIngest
                ))
            }
        }

        return InspectedSQLiteLibrary(libraryId: resolvedLibId, name: libName, assetCount: assetCount, roots: roots)
    }

    /// 读取 `<dbDir>/potagsd.log` 末尾若干行，供 UI 直接展示守护进程启动/运行报错
    public static func readLogTail(forDbDir rawDbDir: String, maxBytes: Int = 16_384) -> String {
        let logPath = POTagsDaemonPaths.logFilePath(forDbDir: rawDbDir)
        guard let handle = FileHandle(forReadingAtPath: logPath) else {
            return ""
        }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        let start = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Persistent Library Registry (UserDefaults + Security Bookmarks)

public final class LibraryRegistryStore: @unchecked Sendable {
    public static let registryKey = "potags.libraryRegistry.v2"
    public static let activeDbDirKey = "potags.activeLibraryDbDir.v2"
    public static let legacyDaemonLibMapKey = "potags.daemon.libraryMap.v1"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func purgeLegacyDaemonLibraryMap() {
        defaults.removeObject(forKey: Self.legacyDaemonLibMapKey)
    }

    public func loadRecords() -> [KnownLibraryRecord] {
        guard let data = defaults.data(forKey: Self.registryKey),
              let decoded = try? JSONDecoder().decode([KnownLibraryRecord].self, from: data) else {
            return []
        }
        return decoded.sorted { $0.lastOpenedAt > $1.lastOpenedAt }
    }

    public func saveRecords(_ records: [KnownLibraryRecord]) {
        let sorted = records.sorted { $0.lastOpenedAt > $1.lastOpenedAt }
        if let data = try? JSONEncoder().encode(sorted) {
            defaults.set(data, forKey: Self.registryKey)
        }
    }

    public func loadActiveDbDir() -> String? {
        guard let raw = defaults.string(forKey: Self.activeDbDirKey) else { return nil }
        let std = POTagsDaemonPaths.standardizeDirectory(raw)
        return std.isEmpty ? nil : std
    }

    public func saveActiveDbDir(_ dbDir: String?) {
        guard let dbDir else {
            defaults.removeObject(forKey: Self.activeDbDirKey)
            return
        }
        let std = POTagsDaemonPaths.standardizeDirectory(dbDir)
        if std.isEmpty {
            defaults.removeObject(forKey: Self.activeDbDirKey)
        } else {
            defaults.set(std, forKey: Self.activeDbDirKey)
        }
    }

    @discardableResult
    public func upsert(
        name: String,
        dbDir: String,
        rootPaths: [String]? = nil,
        assetCount: Int? = nil,
        iconSymbol: String? = nil,
        markActive: Bool = true
    ) -> [KnownLibraryRecord] {
        let std = POTagsDaemonPaths.standardizeDirectory(dbDir)
        guard !std.isEmpty else { return loadRecords() }
        var records = loadRecords()
        let bookmark = try? URL(fileURLWithPath: std, isDirectory: true).bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = cleanName.isEmpty ? URL(fileURLWithPath: std).lastPathComponent : cleanName

        if let idx = records.firstIndex(where: { POTagsDaemonPaths.standardizeDirectory($0.dbDir) == std }) {
            records[idx].name = effectiveName
            records[idx].lastOpenedAt = Date()
            if let rootPaths { records[idx].cachedRootPaths = rootPaths }
            if let assetCount { records[idx].cachedAssetCount = assetCount }
            if let bookmark { records[idx].bookmarkData = bookmark }
            if let iconSymbol { records[idx].iconSymbol = iconSymbol }
        } else {
            records.insert(
                KnownLibraryRecord(
                    name: effectiveName,
                    dbDir: std,
                    lastOpenedAt: Date(),
                    cachedRootPaths: rootPaths ?? [],
                    cachedAssetCount: assetCount ?? 0,
                    bookmarkData: bookmark,
                    iconSymbol: iconSymbol
                ),
                at: 0
            )
        }
        saveRecords(records)
        if markActive {
            saveActiveDbDir(std)
        }
        return loadRecords()
    }

    @discardableResult
    public func updateIcon(dbDir: String, iconSymbol: String) -> [KnownLibraryRecord] {
        let std = POTagsDaemonPaths.standardizeDirectory(dbDir)
        guard !std.isEmpty else { return loadRecords() }
        var records = loadRecords()
        let trimmed = iconSymbol.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? KnownLibraryRecord.defaultIconSymbol : trimmed
        if let idx = records.firstIndex(where: { POTagsDaemonPaths.standardizeDirectory($0.dbDir) == std }) {
            records[idx].iconSymbol = resolved
            saveRecords(records)
        }
        return loadRecords()
    }

    @discardableResult
    public func remove(dbDir: String) -> [KnownLibraryRecord] {
        let std = POTagsDaemonPaths.standardizeDirectory(dbDir)
        var records = loadRecords()
        records.removeAll { POTagsDaemonPaths.standardizeDirectory($0.dbDir) == std }
        saveRecords(records)
        if loadActiveDbDir() == std {
            saveActiveDbDir(records.first?.dbDir)
        }
        return records
    }
}

/// 聚合同一 `jobType` 下的多条后端任务行（兼容历史多目录挂载产生的未合并队列），
/// 防止前端仅取最新一条 `queued (0/N)` 而屏蔽正在推进的 `running` 任务进度。
public enum DaemonJobAggregator {
    public static func aggregateByType(_ jobs: [BackgroundJob]) -> [String: BackgroundJob] {
        var grouped: [String: [BackgroundJob]] = [:]
        for job in jobs {
            grouped[job.jobType, default: []].append(job)
        }
        var result: [String: BackgroundJob] = [:]
        for (jobType, list) in grouped {
            guard let first = list.first else { continue }
            if list.count == 1 {
                result[jobType] = first
                continue
            }
            let active = list.filter { $0.status != .completed }
            if active.isEmpty {
                result[jobType] = first
                continue
            }
            let statusRank: (JobStatus) -> Int = { status in
                switch status {
                case .running: return 4
                case .queued: return 3
                case .paused: return 2
                case .failed: return 1
                case .completed: return 0
                }
            }
            let primary = active.max { lhs, rhs in
                let lRank = statusRank(lhs.status)
                let rRank = statusRank(rhs.status)
                if lRank != rRank { return lRank < rRank }
                return lhs.updatedAt < rhs.updatedAt
            } ?? active[0]
            let totalProcessed = active.reduce(0) { $0 + $1.processedItems }
            let totalFailed = active.reduce(0) { $0 + $1.failedItems }
            let totalItems = active.reduce(0) { $0 + max(0, $1.totalItems) }
            let latestUpdated = active.map(\.updatedAt).max() ?? primary.updatedAt
            result[jobType] = BackgroundJob(
                jobId: primary.jobId,
                jobType: jobType,
                title: primary.title,
                status: primary.status,
                schedulePolicy: primary.schedulePolicy,
                totalItems: max(1, totalItems),
                processedItems: min(totalItems, totalProcessed),
                failedItems: totalFailed,
                currentItemLabel: primary.currentItemLabel,
                updatedAt: latestUpdated
            )
        }
        return result
    }
}
