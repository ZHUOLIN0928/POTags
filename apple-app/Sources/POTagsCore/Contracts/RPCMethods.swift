// POTAGS-GATE-ALLOW-LINES: 800 | reason: 16 个冻结 RPC 的参数与结果类型按协议顺序维护
import Foundation

// MARK: - Standard RPC Error Codes (protocol_v1.json)

public enum RPCErrorCode: Int, Codable, Sendable, CaseIterable, Hashable {
    case invalidRequest = -32600
    case methodNotFound = -32601
    case invalidParams = -32602
    case libraryNotFound = -32001
    case rootOffline = -32002
    case assetNotFound = -32003
    case vaultLocked = -32004
    case cryptoAuthFailed = -32005
    case mergeConflict = -32006

    public var contractSymbol: String {
        switch self {
        case .invalidRequest: return "INVALID_REQUEST"
        case .methodNotFound: return "METHOD_NOT_FOUND"
        case .invalidParams: return "INVALID_PARAMS"
        case .libraryNotFound: return "LIBRARY_NOT_FOUND"
        case .rootOffline: return "ROOT_OFFLINE"
        case .assetNotFound: return "ASSET_NOT_FOUND"
        case .vaultLocked: return "VAULT_LOCKED"
        case .cryptoAuthFailed: return "CRYPTO_AUTH_FAILED"
        case .mergeConflict: return "MERGE_CONFLICT"
        }
    }

    public var localizedMessage: String {
        switch self {
        case .invalidRequest: return "无效的 RPC 请求格式"
        case .methodNotFound: return "后端未实现该 RPC 方法"
        case .invalidParams: return "请求参数不合法"
        case .libraryNotFound: return "未找到指定的资源库"
        case .rootOffline: return "目标磁盘或目录当前处于离线状态"
        case .assetNotFound: return "未找到对应的媒体资产"
        case .vaultLocked: return "隐私加密库尚未解锁"
        case .cryptoAuthFailed: return "加密归档口令校验失败或文件损坏"
        case .mergeConflict: return "资源库合并发生冲突"
        }
    }
}

public enum POTagsBackendError: Error, LocalizedError, Sendable, Equatable {
    case rpc(code: RPCErrorCode?, rawCode: Int, message: String)
    case socketUnavailable(path: String, reason: String)
    case transportError(String)
    case decodingError(String)
    case invalidState(String)

    public var errorDescription: String? {
        switch self {
        case .rpc(let code, let rawCode, let message):
            let symbol = code?.contractSymbol ?? "RPC_\(rawCode)"
            return "[\(symbol)] \(message)"
        case .socketUnavailable(let path, let reason):
            return "无法连接到 potagsd (\(path))：\(reason)"
        case .transportError(let detail):
            return "RPC 传输异常：\(detail)"
        case .decodingError(let detail):
            return "响应解码失败：\(detail)"
        case .invalidState(let detail):
            return detail
        }
    }
}

// MARK: - Canonical 16 RPC Method Names (protocol_v1.json)

public enum RPCMethodName: String, Sendable, CaseIterable {
    case systemPing = "system.ping"
    case libraryCreate = "library.create"
    case libraryMountRoot = "library.mount_root"
    case libraryMerge = "library.merge"
    case libraryUnmerge = "library.unmerge"
    case libraryExportIndex = "library.export_index"
    case libraryImportRemap = "library.import_remap"
    case assetsList = "assets.list"
    case assetsDetail = "assets.detail"
    case assetsUpsertSignal = "assets.upsert_signal"
    case searchQuery = "search.query"
    case albumsList = "albums.list"
    case jobsStatus = "jobs.status"
    case jobsSetPolicy = "jobs.set_policy"
    case exportCreate = "export.create"
    case exportRestoreEncrypted = "export.restore_encrypted"
}

// MARK: - 1. system.ping

public struct EmptyParams: Codable, Sendable, Equatable {
    public init() {}
}

public struct SystemPingResult: Codable, Sendable, Equatable {
    public let engineVersion: String
    public let contractVersion: String
    public let uptimeSec: Int
    public let dbPath: String?
    public let modelsStatus: DaemonModelsStatus?

    enum CodingKeys: String, CodingKey {
        case engineVersion = "engine_version"
        case contractVersion = "contract_version"
        case uptimeSec = "uptime_sec"
        case dbPath = "db_path"
        case modelsStatus = "models_status"
    }

    public init(
        engineVersion: String,
        contractVersion: String,
        uptimeSec: Int,
        dbPath: String? = nil,
        modelsStatus: DaemonModelsStatus? = nil
    ) {
        self.engineVersion = engineVersion
        self.contractVersion = contractVersion
        self.uptimeSec = uptimeSec
        self.dbPath = dbPath
        self.modelsStatus = modelsStatus
    }
}

// MARK: - 2. library.create

public struct LibraryCreateParams: Codable, Sendable, Equatable {
    public let name: String
    public let dbDir: String
    public let initialRootPaths: [String]

    enum CodingKeys: String, CodingKey {
        case name
        case dbDir = "db_dir"
        case initialRootPaths = "initial_root_paths"
    }

    public init(name: String, dbDir: String, initialRootPaths: [String]) {
        self.name = name
        self.dbDir = dbDir
        self.initialRootPaths = initialRootPaths
    }
}

public struct LibraryCreateResult: Codable, Sendable, Equatable {
    public let libraryId: String
    public let watchRootIds: [String]
    public let initialScanJobId: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case watchRootIds = "watch_root_ids"
        case initialScanJobId = "initial_scan_job_id"
    }

    public init(libraryId: String, watchRootIds: [String], initialScanJobId: String) {
        self.libraryId = libraryId
        self.watchRootIds = watchRootIds
        self.initialScanJobId = initialScanJobId
    }
}

// MARK: - 3. library.mount_root

public struct LibraryMountRootParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let absPath: String
    public let displayName: String?
    public let autoIngestNew: Bool?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case absPath = "abs_path"
        case displayName = "display_name"
        case autoIngestNew = "auto_ingest_new"
    }

    public init(libraryId: String, absPath: String, displayName: String? = nil, autoIngestNew: Bool? = true) {
        self.libraryId = libraryId
        self.absPath = absPath
        self.displayName = displayName
        self.autoIngestNew = autoIngestNew
    }
}

public struct LibraryMountRootResult: Codable, Sendable, Equatable {
    public let rootId: String
    public let scanJobId: String

    enum CodingKeys: String, CodingKey {
        case rootId = "root_id"
        case scanJobId = "scan_job_id"
    }

    public init(rootId: String, scanJobId: String) {
        self.rootId = rootId
        self.scanJobId = scanJobId
    }
}

// MARK: - 4. library.merge

public struct LibraryMergeParams: Codable, Sendable, Equatable {
    public let targetLibraryId: String
    public let sourceLibraryDbPath: String

    enum CodingKeys: String, CodingKey {
        case targetLibraryId = "target_library_id"
        case sourceLibraryDbPath = "source_library_db_path"
    }

    public init(targetLibraryId: String, sourceLibraryDbPath: String) {
        self.targetLibraryId = targetLibraryId
        self.sourceLibraryDbPath = sourceLibraryDbPath
    }
}

public struct LibraryMergeResult: Codable, Sendable, Equatable {
    public let attachedLibraryId: String
    public let importedAssets: Int
    public let dedupedAssets: Int

    enum CodingKeys: String, CodingKey {
        case attachedLibraryId = "attached_library_id"
        case importedAssets = "imported_assets"
        case dedupedAssets = "deduped_assets"
    }

    public init(attachedLibraryId: String, importedAssets: Int, dedupedAssets: Int) {
        self.attachedLibraryId = attachedLibraryId
        self.importedAssets = importedAssets
        self.dedupedAssets = dedupedAssets
    }
}

// MARK: - 5. library.unmerge

public struct LibraryUnmergeParams: Codable, Sendable, Equatable {
    public let targetLibraryId: String
    public let attachedLibraryId: String
    public let exportDetachedDbPath: String?

    enum CodingKeys: String, CodingKey {
        case targetLibraryId = "target_library_id"
        case attachedLibraryId = "attached_library_id"
        case exportDetachedDbPath = "export_detached_db_path"
    }

    public init(targetLibraryId: String, attachedLibraryId: String, exportDetachedDbPath: String? = nil) {
        self.targetLibraryId = targetLibraryId
        self.attachedLibraryId = attachedLibraryId
        self.exportDetachedDbPath = exportDetachedDbPath
    }
}

public struct LibraryUnmergeResult: Codable, Sendable, Equatable {
    public let detachedAssets: Int
    public let detachedAlbums: Int

    enum CodingKeys: String, CodingKey {
        case detachedAssets = "detached_assets"
        case detachedAlbums = "detached_albums"
    }

    public init(detachedAssets: Int, detachedAlbums: Int) {
        self.detachedAssets = detachedAssets
        self.detachedAlbums = detachedAlbums
    }
}

// MARK: - 6. library.export_index

public struct LibraryExportIndexParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let outputPath: String
    public let includeThumbnails: Bool

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case outputPath = "output_path"
        case includeThumbnails = "include_thumbnails"
    }

    public init(libraryId: String, outputPath: String, includeThumbnails: Bool) {
        self.libraryId = libraryId
        self.outputPath = outputPath
        self.includeThumbnails = includeThumbnails
    }
}

public struct LibraryExportIndexResult: Codable, Sendable, Equatable {
    public let outputPath: String
    public let manifestBlake3: String

    enum CodingKeys: String, CodingKey {
        case outputPath = "output_path"
        case manifestBlake3 = "manifest_blake3"
    }

    public init(outputPath: String, manifestBlake3: String) {
        self.outputPath = outputPath
        self.manifestBlake3 = manifestBlake3
    }
}

// MARK: - 7. library.import_remap

public struct LibraryImportRemapParams: Codable, Sendable, Equatable {
    public let packagePath: String
    public let targetRootPaths: [String]
    public let autoLinkUntracked: Bool

    enum CodingKeys: String, CodingKey {
        case packagePath = "package_path"
        case targetRootPaths = "target_root_paths"
        case autoLinkUntracked = "auto_link_untracked"
    }

    public init(packagePath: String, targetRootPaths: [String], autoLinkUntracked: Bool) {
        self.packagePath = packagePath
        self.targetRootPaths = targetRootPaths
        self.autoLinkUntracked = autoLinkUntracked
    }
}

public struct LibraryImportRemapResult: Codable, Sendable, Equatable {
    public let libraryId: String
    public let remappedFiles: Int
    public let missingFiles: Int
    public let untrackedDiscoveredPaths: [String]

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case remappedFiles = "remapped_files"
        case missingFiles = "missing_files"
        case untrackedDiscoveredPaths = "untracked_discovered_paths"
    }

    public init(
        libraryId: String,
        remappedFiles: Int,
        missingFiles: Int,
        untrackedDiscoveredPaths: [String]
    ) {
        self.libraryId = libraryId
        self.remappedFiles = remappedFiles
        self.missingFiles = missingFiles
        self.untrackedDiscoveredPaths = untrackedDiscoveredPaths
    }
}

// MARK: - 8. assets.list

public struct AssetsListParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let albumId: String?
    public let aiProvenanceKind: AIProvenanceKind?
    public let onlineOnly: Bool?
    public let cursor: String?
    public let limit: Int

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case albumId = "album_id"
        case aiProvenanceKind = "ai_provenance_kind"
        case onlineOnly = "online_only"
        case cursor
        case limit
    }

    public init(
        libraryId: String,
        albumId: String? = nil,
        aiProvenanceKind: AIProvenanceKind? = nil,
        onlineOnly: Bool? = nil,
        cursor: String? = nil,
        limit: Int = 500
    ) {
        self.libraryId = libraryId
        self.albumId = albumId
        self.aiProvenanceKind = aiProvenanceKind
        self.onlineOnly = onlineOnly
        self.cursor = cursor
        self.limit = limit
    }
}

public struct AssetsListResult: Codable, Sendable, Equatable {
    public let items: [AssetSummary]
    public let nextCursor: String?
    public let totalCount: Int

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursor = "next_cursor"
        case totalCount = "total_count"
    }

    public init(items: [AssetSummary], nextCursor: String?, totalCount: Int) {
        self.items = items
        self.nextCursor = nextCursor
        self.totalCount = totalCount
    }
}

// MARK: - 9. assets.detail

public struct AssetsDetailParams: Codable, Sendable, Equatable {
    public let assetId: String

    enum CodingKeys: String, CodingKey {
        case assetId = "asset_id"
    }

    public init(assetId: String) {
        self.assetId = assetId
    }
}

public struct AssetsDetailResult: Codable, Sendable, Equatable {
    public let asset: AssetSummary
    public let files: [FileInstance]
    public let signals: [AssetSignal]

    public init(asset: AssetSummary, files: [FileInstance], signals: [AssetSignal]) {
        self.asset = asset
        self.files = files
        self.signals = signals
    }
}

// MARK: - 10. assets.upsert_signal

public struct AssetsUpsertSignalParams: Codable, Sendable, Equatable {
    public let assetId: String
    public let signalType: String
    public let extractorName: String
    public let extractorVersion: String
    public let confidence: Double?
    public let textSummary: String?
    public let payloadJson: JSONValue

    enum CodingKeys: String, CodingKey {
        case assetId = "asset_id"
        case signalType = "signal_type"
        case extractorName = "extractor_name"
        case extractorVersion = "extractor_version"
        case confidence
        case textSummary = "text_summary"
        case payloadJson = "payload_json"
    }

    public init(
        assetId: String,
        signalType: String,
        extractorName: String,
        extractorVersion: String,
        confidence: Double? = nil,
        textSummary: String? = nil,
        payloadJson: JSONValue
    ) {
        self.assetId = assetId
        self.signalType = signalType
        self.extractorName = extractorName
        self.extractorVersion = extractorVersion
        self.confidence = confidence
        self.textSummary = textSummary
        self.payloadJson = payloadJson
    }
}

public struct AssetsUpsertSignalResult: Codable, Sendable, Equatable {
    public let signalId: String
    public let userTags: JSONValue?

    enum CodingKeys: String, CodingKey {
        case signalId = "signal_id"
        case userTags = "user_tags"
    }

    public init(signalId: String, userTags: JSONValue? = nil) {
        self.signalId = signalId
        self.userTags = userTags
    }
}

public struct SearchMatchMeta: Codable, Sendable, Hashable {
    public let score: Double
    public let primaryChannel: String
    public let channels: [String]

    enum CodingKeys: String, CodingKey {
        case score
        case primaryChannel = "primary_channel"
        case channels
    }

    public init(score: Double, primaryChannel: String, channels: [String]) {
        self.score = score
        self.primaryChannel = primaryChannel
        self.channels = channels
    }
}

// MARK: - 11. search.query

public struct SearchFilters: Codable, Sendable, Equatable {
    public let aiProvenanceKind: AIProvenanceKind?
    public let mediaKind: MediaKind?
    public let hasOcr: Bool?
    public let dateFrom: String?
    public let dateTo: String?

    enum CodingKeys: String, CodingKey {
        case aiProvenanceKind = "ai_provenance_kind"
        case mediaKind = "media_kind"
        case hasOcr = "has_ocr"
        case dateFrom = "date_from", dateTo = "date_to"
    }

    public init(
        aiProvenanceKind: AIProvenanceKind? = nil,
        mediaKind: MediaKind? = nil,
        hasOcr: Bool? = nil,
        dateFrom: String? = nil,
        dateTo: String? = nil
    ) {
        self.aiProvenanceKind = aiProvenanceKind
        self.mediaKind = mediaKind
        self.hasOcr = hasOcr
        self.dateFrom = dateFrom
        self.dateTo = dateTo
    }
}

public struct SearchQueryParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let query: String
    public let filters: SearchFilters?
    public let limit: Int
    public let phase: String?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case query
        case filters
        case limit
        case phase
    }

    public init(
        libraryId: String,
        query: String,
        filters: SearchFilters? = nil,
        limit: Int = 200,
        phase: String? = nil
    ) {
        self.libraryId = libraryId
        self.query = query
        self.filters = filters
        self.limit = limit
        self.phase = phase
    }
}

public struct SearchQueryResult: Codable, Sendable, Equatable {
    public let items: [AssetSummary]
    public let totalMatched: Int
    public let searchStage: String?
    public let hasMorePhases: Bool?
    public let queryIntent: String?

    enum CodingKeys: String, CodingKey {
        case items
        case totalMatched = "total_matched"
        case searchStage = "search_stage"
        case hasMorePhases = "has_more_phases"
        case queryIntent = "query_intent"
    }

    public init(
        items: [AssetSummary],
        totalMatched: Int,
        searchStage: String? = nil,
        hasMorePhases: Bool? = nil,
        queryIntent: String? = nil
    ) {
        self.items = items
        self.totalMatched = totalMatched
        self.searchStage = searchStage
        self.hasMorePhases = hasMorePhases
        self.queryIntent = queryIntent
    }
}

// MARK: - 12. albums.list

public struct AlbumsListParams: Codable, Sendable, Equatable {
    public let libraryId: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
    }

    public init(libraryId: String) {
        self.libraryId = libraryId
    }
}

public struct AlbumsListResult: Codable, Sendable, Equatable {
    public let smartAlbums: [AlbumSummary]
    public let userAlbums: [AlbumSummary]

    enum CodingKeys: String, CodingKey {
        case smartAlbums = "smart_albums"
        case userAlbums = "user_albums"
    }

    public init(smartAlbums: [AlbumSummary], userAlbums: [AlbumSummary]) {
        self.smartAlbums = smartAlbums
        self.userAlbums = userAlbums
    }
}

// MARK: - 13. jobs.status

public struct JobsStatusParams: Codable, Sendable, Equatable {
    public let libraryId: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
    }

    public init(libraryId: String) {
        self.libraryId = libraryId
    }
}

public struct JobsStatusResult: Codable, Sendable, Equatable {
    public let globalPolicy: JobPolicy
    public let overallProgress: Double
    public let activeSummary: String
    public let resourceBudget: ResourceBudget?
    public let modelsStatus: DaemonModelsStatus?
    public let jobs: [BackgroundJob]

    enum CodingKeys: String, CodingKey {
        case globalPolicy = "global_policy"
        case overallProgress = "overall_progress"
        case activeSummary = "active_summary"
        case resourceBudget = "resource_budget"
        case modelsStatus = "models_status"
        case jobs
    }

    public init(
        globalPolicy: JobPolicy,
        overallProgress: Double,
        activeSummary: String,
        resourceBudget: ResourceBudget? = nil,
        modelsStatus: DaemonModelsStatus? = nil,
        jobs: [BackgroundJob]
    ) {
        self.globalPolicy = globalPolicy
        self.overallProgress = overallProgress
        self.activeSummary = activeSummary
        self.resourceBudget = resourceBudget
        self.modelsStatus = modelsStatus
        self.jobs = jobs
    }
}

// MARK: - 14. jobs.set_policy

public struct JobsSetPolicyParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let policy: JobPolicy

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case policy
    }

    public init(libraryId: String, policy: JobPolicy) {
        self.libraryId = libraryId
        self.policy = policy
    }
}

public struct JobsSetPolicyResult: Codable, Sendable, Equatable {
    public let appliedPolicy: JobPolicy

    enum CodingKeys: String, CodingKey {
        case appliedPolicy = "applied_policy"
    }

    public init(appliedPolicy: JobPolicy) {
        self.appliedPolicy = appliedPolicy
    }
}

// MARK: - 15. export.create

public struct ExportCreateParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let assetIds: [String]
    public let mode: ExportMode
    public let targetPath: String
    public let passphraseRef: String?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case assetIds = "asset_ids"
        case mode
        case targetPath = "target_path"
        case passphraseRef = "passphrase_ref"
    }

    public init(
        libraryId: String,
        assetIds: [String],
        mode: ExportMode,
        targetPath: String,
        passphraseRef: String? = nil
    ) {
        self.libraryId = libraryId
        self.assetIds = assetIds
        self.mode = mode
        self.targetPath = targetPath
        self.passphraseRef = passphraseRef
    }
}

public struct ExportCreateResult: Codable, Sendable, Equatable {
    public let jobId: String
    public let exportId: String
    public let recoveryKey: String?
    public let archivePath: String?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case exportId = "export_id"
        case recoveryKey = "recovery_key"
        case archivePath = "archive_path"
    }

    public init(
        jobId: String,
        exportId: String,
        recoveryKey: String? = nil,
        archivePath: String? = nil
    ) {
        self.jobId = jobId
        self.exportId = exportId
        self.recoveryKey = recoveryKey
        self.archivePath = archivePath
    }
}

// MARK: - 16. export.restore_encrypted

public struct ExportRestoreEncryptedParams: Codable, Sendable, Equatable {
    public let archivePath: String
    public let restoreDir: String
    public let passphraseRef: String

    enum CodingKeys: String, CodingKey {
        case archivePath = "archive_path"
        case restoreDir = "restore_dir"
        case passphraseRef = "passphrase_ref"
    }

    public init(archivePath: String, restoreDir: String, passphraseRef: String) {
        self.archivePath = archivePath
        self.restoreDir = restoreDir
        self.passphraseRef = passphraseRef
    }
}

public struct ExportRestoreEncryptedResult: Codable, Sendable, Equatable {
    public let jobId: String
    public let restoredLibraryId: String

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case restoredLibraryId = "restored_library_id"
    }

    public init(jobId: String, restoredLibraryId: String) {
        self.jobId = jobId
        self.restoredLibraryId = restoredLibraryId
    }
}
