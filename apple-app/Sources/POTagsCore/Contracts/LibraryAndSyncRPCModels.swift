import Foundation

// MARK: - Package D RPC Method Names (Backward-Compatible Extension)

public enum PackageDRPCMethodName: String, Sendable, CaseIterable {
    case libraryList = "library.list"
    case libraryListRoots = "library.list_roots"
    case libraryRemoveRoot = "library.remove_root"
    case libraryRescanRoot = "library.rescan_root"
    case assetsUpdate = "assets.update"
    case assetsTrash = "assets.trash"
    case assetsRestore = "assets.restore"
    case albumsCreate = "albums.create"
    case albumsRename = "albums.rename"
    case albumsDelete = "albums.delete"
    case albumsAddAssets = "albums.add_assets"
    case albumsRemoveAssets = "albums.remove_assets"
    case peopleList = "people.list"
    case peopleAssets = "people.assets"
    case peopleUpdate = "people.update"
    case jobsTogglePause = "jobs.toggle_pause"
    case jobsRetry = "jobs.retry"
    case jobsReanalyze = "jobs.reanalyze"
}

// MARK: - Video Search Matched Segment (Package D 9.4)

public struct VideoSearchMatchedSegment: Codable, Sendable, Hashable {
    public let startMs: Int
    public let endMs: Int
    public let seekMs: Int?
    public let source: String
    public let snippet: String?
    public let score: Double?

    enum CodingKeys: String, CodingKey {
        case startMs = "start_ms"
        case endMs = "end_ms"
        case seekMs = "seek_ms"
        case source
        case snippet
        case score
    }

    public init(startMs: Int, endMs: Int, source: String, snippet: String? = nil, score: Double? = nil, seekMs: Int? = nil) {
        self.startMs = startMs
        self.endMs = endMs
        self.seekMs = seekMs
        self.source = source
        self.snippet = snippet
        self.score = score
    }
}

public extension VideoSearchMatchedSegment {
    var jumpMs: Int {
        guard let seekMs, startMs >= 0, seekMs >= startMs, seekMs < endMs else { return max(0, startMs) }
        return seekMs
    }

    func isValidJump(durationMs: Int?) -> Bool {
        guard startMs >= 0, endMs > startMs else { return false }
        guard let durationMs, durationMs > 0 else { return true }
        return jumpMs < durationMs
    }
}

public extension AssetSummary {
    /// Fall back to a single jump from older daemons. Avoid duplicate SwiftUI IDs.
    var videoSearchJumps: [VideoSearchMatchedSegment] {
        guard mediaKind == .video else { return [] }
        var seen = Set<Int>()
        var jumps: [VideoSearchMatchedSegment] = []
        for hit in matchedSegments ?? [] {
            guard hit.isValidJump(durationMs: durationMs), seen.insert(hit.jumpMs).inserted else { continue }
            jumps.append(hit)
            if jumps.count == 5 { break }
        }
        if jumps.isEmpty, let hit = matchedSegment, hit.isValidJump(durationMs: durationMs) {
            jumps.append(hit)
        }
        return jumps
    }
}

// MARK: - Library Discovery & Watch Roots Management (Package D 9.3)

public struct RemoteLibrarySummary: Codable, Sendable, Identifiable, Hashable {
    public let libraryId: String
    public let name: String
    public let isPrimary: Bool
    public let mergeState: String
    public let assetCount: Int
    public let rootCount: Int
    public let createdAt: String?
    public let updatedAt: String?

    public var id: String { libraryId }

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case name
        case isPrimary = "is_primary"
        case mergeState = "merge_state"
        case assetCount = "asset_count"
        case rootCount = "root_count"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        libraryId: String,
        name: String,
        isPrimary: Bool = true,
        mergeState: String = "active",
        assetCount: Int = 0,
        rootCount: Int = 0,
        createdAt: String? = nil,
        updatedAt: String? = nil
    ) {
        self.libraryId = libraryId
        self.name = name
        self.isPrimary = isPrimary
        self.mergeState = mergeState
        self.assetCount = assetCount
        self.rootCount = rootCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct LibraryListResult: Codable, Sendable, Equatable {
    public let dbPath: String
    public let defaultLibraryId: String?
    public let libraries: [RemoteLibrarySummary]

    enum CodingKeys: String, CodingKey {
        case dbPath = "db_path"
        case defaultLibraryId = "default_library_id"
        case libraries
    }

    public init(dbPath: String, defaultLibraryId: String?, libraries: [RemoteLibrarySummary]) {
        self.dbPath = dbPath
        self.defaultLibraryId = defaultLibraryId
        self.libraries = libraries
    }
}

public struct LibraryListRootsParams: Codable, Sendable, Equatable {
    public let libraryId: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
    }

    public init(libraryId: String) {
        self.libraryId = libraryId
    }
}

public struct RemoteWatchRoot: Codable, Sendable, Identifiable, Hashable {
    public let rootId: String
    public let originLibraryId: String
    public let displayName: String
    public let absPath: String
    public let isOnline: Bool
    public let autoIngestNew: Bool
    public let lastSeenAt: String?
    public let assetCount: Int

    public var id: String { rootId }

    enum CodingKeys: String, CodingKey {
        case rootId = "root_id"
        case originLibraryId = "origin_library_id"
        case displayName = "display_name"
        case absPath = "abs_path"
        case isOnline = "is_online"
        case autoIngestNew = "auto_ingest_new"
        case lastSeenAt = "last_seen_at"
        case assetCount = "asset_count"
    }

    public func toWatchRootInfo() -> WatchRootInfo {
        WatchRootInfo(
            rootId: rootId,
            originLibraryId: originLibraryId,
            displayName: displayName,
            absPath: absPath,
            isOnline: isOnline,
            assetCount: assetCount,
            autoIngestNew: autoIngestNew
        )
    }
}

public struct LibraryListRootsResult: Codable, Sendable, Equatable {
    public let roots: [RemoteWatchRoot]

    public init(roots: [RemoteWatchRoot]) {
        self.roots = roots
    }
}

public struct LibraryRescanRootParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let rootId: String?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case rootId = "root_id"
    }

    public init(libraryId: String, rootId: String? = nil) {
        self.libraryId = libraryId
        self.rootId = rootId
    }
}

public struct LibraryRescanRootResult: Codable, Sendable, Equatable {
    public let libraryId: String
    public let addedAssets: Int
    public let markedMissing: Int
    public let recoveredFiles: Int

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case addedAssets = "added_assets"
        case markedMissing = "marked_missing"
        case recoveredFiles = "recovered_files"
    }
}

public struct LibraryRemoveRootParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let rootId: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case rootId = "root_id"
    }

    public init(libraryId: String, rootId: String) {
        self.libraryId = libraryId
        self.rootId = rootId
    }
}

public struct LibraryRemoveRootResult: Codable, Sendable, Equatable {
    public let removedRootId: String
    public let removedAssets: Int

    enum CodingKeys: String, CodingKey {
        case removedRootId = "removed_root_id"
        case removedAssets = "removed_assets"
    }
}

// MARK: - Asset, Album, People & Job Mutations (Package D 9.1 & 9.2)

public struct AssetsUpdateParams: Codable, Sendable, Equatable {
    public let assetId: String
    public let isFavorite: Bool?
    public let rating: Int?

    enum CodingKeys: String, CodingKey {
        case assetId = "asset_id"
        case isFavorite = "is_favorite"
        case rating
    }

    public init(assetId: String, isFavorite: Bool? = nil, rating: Int? = nil) {
        self.assetId = assetId
        self.isFavorite = isFavorite
        self.rating = rating
    }
}

public struct AssetsUpdateResult: Codable, Sendable, Equatable {
    public let asset: AssetSummary
}

public struct AssetsBatchIdsParams: Codable, Sendable, Equatable {
    public let assetIds: [String]

    enum CodingKeys: String, CodingKey {
        case assetIds = "asset_ids"
    }

    public init(assetIds: [String]) {
        self.assetIds = assetIds
    }
}

public struct AssetsTrashResult: Codable, Sendable, Equatable {
    public let trashed: Int
}

public struct AssetsRestoreResult: Codable, Sendable, Equatable {
    public let restored: Int
}

public struct AlbumsCreateParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let title: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case title
    }

    public init(libraryId: String, title: String) {
        self.libraryId = libraryId
        self.title = title
    }
}

public struct AlbumsRenameParams: Codable, Sendable, Equatable {
    public let albumId: String
    public let title: String

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case title
    }

    public init(albumId: String, title: String) {
        self.albumId = albumId
        self.title = title
    }
}

public struct AlbumsRenameResult: Codable, Sendable, Equatable {
    public let albumId: String
    public let title: String

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case title
    }
}

public struct AlbumsDeleteParams: Codable, Sendable, Equatable {
    public let albumId: String

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
    }

    public init(albumId: String) {
        self.albumId = albumId
    }
}

public struct AlbumsDeleteResult: Codable, Sendable, Equatable {
    public let deleted: Bool
    public let albumId: String

    enum CodingKeys: String, CodingKey {
        case deleted
        case albumId = "album_id"
    }
}

public struct AlbumsModifyAssetsParams: Codable, Sendable, Equatable {
    public let albumId: String
    public let assetIds: [String]

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case assetIds = "asset_ids"
    }

    public init(albumId: String, assetIds: [String]) {
        self.albumId = albumId
        self.assetIds = assetIds
    }
}

public struct AlbumsAddAssetsResult: Codable, Sendable, Equatable {
    public let albumId: String
    public let added: Int

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case added
    }
}

public struct AlbumsRemoveAssetsResult: Codable, Sendable, Equatable {
    public let albumId: String
    public let removed: Int

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case removed
    }
}

public struct PeopleListParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let includeHidden: Bool?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case includeHidden = "include_hidden"
    }

    public init(libraryId: String, includeHidden: Bool? = false) {
        self.libraryId = libraryId
        self.includeHidden = includeHidden
    }
}

public struct RemotePersonSummary: Codable, Sendable, Identifiable, Hashable {
    public let personId: String
    public let name: String
    public let isFavorite: Bool
    public let isHidden: Bool
    public let assetCount: Int
    public let coverAssetId: String
    public let coverBbox: JSONValue?

    public var id: String { personId }

    enum CodingKeys: String, CodingKey {
        case personId = "person_id"
        case name
        case isFavorite = "is_favorite"
        case isHidden = "is_hidden"
        case assetCount = "asset_count"
        case coverAssetId = "cover_asset_id"
        case coverBbox = "cover_bbox"
    }

    public var coverFaceRect: FaceNormalizedRect? {
        guard let obj = coverBbox?.objectValue,
              case .number(let x) = obj["x"],
              case .number(let y) = obj["y"],
              case .number(let w) = obj["width"],
              case .number(let h) = obj["height"],
              w > 0, h > 0 else { return nil }
        return FaceNormalizedRect(x: x, y: y, width: w, height: h)
    }
}

public struct PeopleListResult: Codable, Sendable, Equatable {
    public let people: [RemotePersonSummary]
    public let hiddenCount: Int

    enum CodingKeys: String, CodingKey {
        case people
        case hiddenCount = "hidden_count"
    }
}

public struct PeopleAssetsParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let personId: String
    public let limit: Int?
    public let cursor: String?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case personId = "person_id"
        case limit
        case cursor
    }

    public init(libraryId: String, personId: String, limit: Int? = 500, cursor: String? = nil) {
        self.libraryId = libraryId
        self.personId = personId
        self.limit = limit
        self.cursor = cursor
    }
}

public struct PeopleUpdateParams: Codable, Sendable, Equatable {
    public let personId: String?
    public let action: String
    public let libraryId: String?
    public let name: String?
    public let coverAssetId: String?
    public let items: [PeopleBatchUnassignItem]?

    enum CodingKeys: String, CodingKey {
        case personId = "person_id"
        case action
        case libraryId = "library_id"
        case name
        case coverAssetId = "cover_asset_id"
        case items
    }

    public init(
        personId: String? = nil,
        action: String,
        libraryId: String? = nil,
        name: String? = nil,
        coverAssetId: String? = nil,
        items: [PeopleBatchUnassignItem]? = nil
    ) {
        self.personId = personId
        self.action = action
        self.libraryId = libraryId
        self.name = name
        self.coverAssetId = coverAssetId
        self.items = items
    }
}

public struct JobIdParams: Codable, Sendable, Equatable {
    public let jobId: String

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
    }

    public init(jobId: String) {
        self.jobId = jobId
    }
}

public struct JobMutationResult: Codable, Sendable, Equatable {
    public let jobId: String
    public let status: String

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case status
    }
}
