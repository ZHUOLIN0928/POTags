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
    public let coremlCircuitTrips: Int?

    enum CodingKeys: String, CodingKey {
        case engineVersion = "engine_version"
        case contractVersion = "contract_version"
        case uptimeSec = "uptime_sec"
        case dbPath = "db_path"
        case modelsStatus = "models_status"
        case coremlCircuitTrips = "coreml_circuit_trips"
    }

    public init(
        engineVersion: String,
        contractVersion: String,
        uptimeSec: Int,
        dbPath: String? = nil,
        modelsStatus: DaemonModelsStatus? = nil,
        coremlCircuitTrips: Int? = nil
    ) {
        self.engineVersion = engineVersion
        self.contractVersion = contractVersion
        self.uptimeSec = uptimeSec
        self.dbPath = dbPath
        self.modelsStatus = modelsStatus
        self.coremlCircuitTrips = coremlCircuitTrips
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
    enum CodingKeys: String, CodingKey { case assetId = "asset_id" }
    public init(assetId: String) { self.assetId = assetId }
}

public struct AssetsDetailResult: Codable, Sendable, Equatable {
    public let asset: AssetSummary
    public let files: [FileInstance]
    public let signals: [AssetSignal]

    public init(asset: AssetSummary, files: [FileInstance], signals: [AssetSignal]) {
        self.asset = asset; self.files = files; self.signals = signals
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
    enum CodingKeys: String, CodingKey { case libraryId = "library_id" }
    public init(libraryId: String) { self.libraryId = libraryId }
}

public struct AlbumsListResult: Codable, Sendable, Equatable {
    public let smartAlbums: [AlbumSummary]
    public let userAlbums: [AlbumSummary]

    enum CodingKeys: String, CodingKey {
        case smartAlbums = "smart_albums"
        case userAlbums = "user_albums"
    }

    public init(smartAlbums: [AlbumSummary], userAlbums: [AlbumSummary]) {
        self.smartAlbums = smartAlbums; self.userAlbums = userAlbums
    }
}

// MARK: - 13. jobs.status

public struct JobsStatusParams: Codable, Sendable, Equatable {
    public let libraryId: String
    enum CodingKeys: String, CodingKey { case libraryId = "library_id" }
    public init(libraryId: String) { self.libraryId = libraryId }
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
    enum CodingKeys: String, CodingKey { case appliedPolicy = "applied_policy" }
    public init(appliedPolicy: JobPolicy) { self.appliedPolicy = appliedPolicy }
}
