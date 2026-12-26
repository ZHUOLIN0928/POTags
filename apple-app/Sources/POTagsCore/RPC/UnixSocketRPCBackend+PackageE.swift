import Foundation

/// Wave 2 任务包 E RPC 扩展：资源库重命名 (`library.rename`) 与任务优先级插队 (`jobs.prioritize`)
public extension UnixSocketRPCBackend {
    func libraryRename(_ params: LibraryRenameParams) async throws -> RemoteLibrarySummary {
        try await callRaw(methodName: "library.rename", params: params)
    }

    func jobsPrioritize(_ params: JobsPrioritizeParams) async throws -> JobsPrioritizeResult {
        try await callRaw(methodName: "jobs.prioritize", params: params)
    }
}

public struct LibraryRenameParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let name: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case name
    }

    public init(libraryId: String, name: String) {
        self.libraryId = libraryId
        self.name = name
    }
}

public struct JobsPrioritizeParams: Codable, Sendable, Equatable {
    public let libraryId: String?
    public let albumId: String?
    public let assetIds: [String]?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case albumId = "album_id"
        case assetIds = "asset_ids"
    }

    public init(libraryId: String? = nil, albumId: String? = nil, assetIds: [String]? = nil) {
        self.libraryId = libraryId
        self.albumId = albumId
        self.assetIds = assetIds
    }
}

public struct JobsPrioritizeResult: Codable, Sendable, Equatable {
    public let libraryId: String?
    public let prioritizedCount: Int
    public let pendingCount: Int
    public let queueSize: Int
    public let assetIds: [String]

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case prioritizedCount = "prioritized_count"
        case pendingCount = "pending_count"
        case queueSize = "queue_size"
        case assetIds = "asset_ids"
    }
}
