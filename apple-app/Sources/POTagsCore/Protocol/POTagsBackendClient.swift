import Foundation

/// 统一后端契约协议：100% 覆盖 code/contracts/rpc/protocol_v1.json 全部 16 个方法。
/// UI 层仅依赖此协议与模型；后端 `potagsd` 就绪后切换实现为 `UnixSocketRPCBackend` 即可无缝联调。
public protocol POTagsBackendClient: Sendable {
    // 1. system.ping
    func systemPing() async throws -> SystemPingResult

    // 2. library.create
    func libraryCreate(_ params: LibraryCreateParams) async throws -> LibraryCreateResult

    // 3. library.mount_root
    func libraryMountRoot(_ params: LibraryMountRootParams) async throws -> LibraryMountRootResult

    // 4. library.merge
    func libraryMerge(_ params: LibraryMergeParams) async throws -> LibraryMergeResult

    // 5. library.unmerge
    func libraryUnmerge(_ params: LibraryUnmergeParams) async throws -> LibraryUnmergeResult

    // 6. library.export_index
    func libraryExportIndex(_ params: LibraryExportIndexParams) async throws -> LibraryExportIndexResult

    // 7. library.import_remap
    func libraryImportRemap(_ params: LibraryImportRemapParams) async throws -> LibraryImportRemapResult

    // 8. assets.list
    func assetsList(_ params: AssetsListParams) async throws -> AssetsListResult

    // 9. assets.detail
    func assetsDetail(_ params: AssetsDetailParams) async throws -> AssetsDetailResult

    // 10. assets.upsert_signal
    func assetsUpsertSignal(_ params: AssetsUpsertSignalParams) async throws -> AssetsUpsertSignalResult

    // 11. search.query
    func searchQuery(_ params: SearchQueryParams) async throws -> SearchQueryResult

    // 12. albums.list
    func albumsList(_ params: AlbumsListParams) async throws -> AlbumsListResult

    // 13. jobs.status
    func jobsStatus(_ params: JobsStatusParams) async throws -> JobsStatusResult

    // 14. jobs.set_policy
    func jobsSetPolicy(_ params: JobsSetPolicyParams) async throws -> JobsSetPolicyResult

    // 15. export.create
    func exportCreate(_ params: ExportCreateParams) async throws -> ExportCreateResult

    // 16. export.restore_encrypted
    func exportRestoreEncrypted(_ params: ExportRestoreEncryptedParams) async throws -> ExportRestoreEncryptedResult
}

// MARK: - Auxiliary Models for Local Interactive Prototype

public struct WatchRootInfo: Identifiable, Sendable, Hashable {
    public let rootId: String
    public let originLibraryId: String
    public var displayName: String
    public let absPath: String
    public var isOnline: Bool
    public var assetCount: Int
    public var autoIngestNew: Bool

    public var id: String { rootId }

    public init(
        rootId: String,
        originLibraryId: String,
        displayName: String,
        absPath: String,
        isOnline: Bool,
        assetCount: Int,
        autoIngestNew: Bool = true
    ) {
        self.rootId = rootId
        self.originLibraryId = originLibraryId
        self.displayName = displayName
        self.absPath = absPath
        self.isOnline = isOnline
        self.assetCount = assetCount
        self.autoIngestNew = autoIngestNew
    }
}

public struct AttachedLibraryInfo: Identifiable, Sendable, Hashable {
    public let libraryId: String
    public let name: String
    public let sourceDbPath: String
    public let mergedAt: String
    public var assetCount: Int
    public var albumCount: Int

    public var id: String { libraryId }

    public init(
        libraryId: String,
        name: String,
        sourceDbPath: String,
        mergedAt: String,
        assetCount: Int,
        albumCount: Int
    ) {
        self.libraryId = libraryId
        self.name = name
        self.sourceDbPath = sourceDbPath
        self.mergedAt = mergedAt
        self.assetCount = assetCount
        self.albumCount = albumCount
    }
}

public struct TaskLogEntry: Identifiable, Sendable, Hashable {
    public let id: UUID
    public let timestamp: String
    public let jobId: String?
    public let message: String
    public let isError: Bool

    public init(
        id: UUID = UUID(),
        timestamp: String,
        jobId: String? = nil,
        message: String,
        isError: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.jobId = jobId
        self.message = message
        self.isError = isError
    }
}

public enum DataSourceMode: String, Sendable, CaseIterable, Identifiable {
    case localFolder
    case goldenFixtures
    case unixSocketRPC

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .localFolder: return "本地目录（只读）"
        case .goldenFixtures: return "内置资料"
        case .unixSocketRPC: return "后端服务（Unix Socket RPC）"
        }
    }

    public var shortBadge: String {
        switch self {
        case .localFolder: return "本地只读引擎"
        case .goldenFixtures: return "内置资料"
        case .unixSocketRPC: return "后端 RPC"
        }
    }
}
