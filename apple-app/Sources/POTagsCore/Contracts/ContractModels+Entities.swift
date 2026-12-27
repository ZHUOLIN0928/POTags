import Foundation

// MARK: - Core Domain Entities (Exact Match to Contracts & Golden Fixtures)

public struct AssetSummary: Codable, Sendable, Identifiable, Hashable {
    public var assetId: String
    public let originLibraryId: String
    public let mediaKind: MediaKind
    public let primaryFilename: String
    public internal(set) var capturedAt: String?
    // Local mirror only. The daemon stores the authoritative source timestamp.
    var clockBaseline: String?
    public let importedAt: String
    public let width: Int?
    public let height: Int?
    public let durationMs: Int?
    public var locationLabel: String?
    public var gpsLatitude: Double?
    public var gpsLongitude: Double?
    public let cameraMake: String?
    public let cameraModel: String?
    public let thumbRelPath: String?
    public var primaryAbsPath: String? = nil
    public var isFavorite: Bool
    public var rating: Int
    public var isOnline: Bool
    public var hashState: HashState
    public var aiProvenanceKind: AIProvenanceKind
    public var files: [FileInstance]?
    public var signals: [AssetSignal]?
    public var matchedSegment: VideoSearchMatchedSegment?
    public var matchedSegments: [VideoSearchMatchedSegment]?
    public var matchMeta: SearchMatchMeta?

    public var id: String { assetId }

    enum CodingKeys: String, CodingKey {
        case assetId = "asset_id"
        case originLibraryId = "origin_library_id"
        case mediaKind = "media_kind"
        case primaryFilename = "primary_filename"
        case capturedAt = "captured_at"
        case importedAt = "imported_at"
        case width
        case height
        case durationMs = "duration_ms"
        case locationLabel = "location_label"
        case gpsLatitude = "gps_latitude"
        case gpsLongitude = "gps_longitude"
        case cameraMake = "camera_make"
        case cameraModel = "camera_model"
        case thumbRelPath = "thumb_rel_path"
        case primaryAbsPath = "primary_abs_path"
        case isFavorite = "is_favorite"
        case rating
        case isOnline = "is_online"
        case hashState = "hash_state"
        case aiProvenanceKind = "ai_provenance_kind"
        case files
        case signals
        case matchedSegment = "matched_segment"
        case matchedSegments = "matched_segments"
        case matchMeta = "match_meta"
    }

    public init(
        assetId: String,
        originLibraryId: String,
        mediaKind: MediaKind,
        primaryFilename: String,
        capturedAt: String?,
        importedAt: String,
        width: Int?,
        height: Int?,
        durationMs: Int?,
        locationLabel: String?,
        gpsLatitude: Double? = nil,
        gpsLongitude: Double? = nil,
        cameraMake: String?,
        cameraModel: String?,
        thumbRelPath: String?,
        primaryAbsPath: String? = nil,
        isFavorite: Bool,
        rating: Int,
        isOnline: Bool,
        hashState: HashState,
        aiProvenanceKind: AIProvenanceKind,
        files: [FileInstance]? = nil,
        signals: [AssetSignal]? = nil,
        matchedSegment: VideoSearchMatchedSegment? = nil,
        matchedSegments: [VideoSearchMatchedSegment]? = nil,
        matchMeta: SearchMatchMeta? = nil
    ) {
        self.assetId = assetId
        self.originLibraryId = originLibraryId
        self.mediaKind = mediaKind
        self.primaryFilename = primaryFilename
        self.capturedAt = capturedAt
        self.importedAt = importedAt
        self.width = width
        self.height = height
        self.durationMs = durationMs
        self.locationLabel = locationLabel
        self.gpsLatitude = gpsLatitude
        self.gpsLongitude = gpsLongitude
        self.cameraMake = cameraMake
        self.cameraModel = cameraModel
        self.thumbRelPath = thumbRelPath
        self.primaryAbsPath = primaryAbsPath
        self.isFavorite = isFavorite
        self.rating = rating
        self.isOnline = isOnline
        self.hashState = hashState
        self.aiProvenanceKind = aiProvenanceKind
        self.files = files
        self.signals = signals
        self.matchedSegment = matchedSegment
        self.matchedSegments = matchedSegments
        self.matchMeta = matchMeta
    }

    public var ocrTextSummary: String? {
        signals?.first(where: { $0.signalType == "ocr_text" })?.textSummary
    }

    public var hasOCRText: Bool {
        guard let text = ocrTextSummary else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var displayDimensions: String? {
        guard let w = width, let h = height, w > 0, h > 0 else { return nil }
        return "\(w) × \(h)"
    }

    public var displayCamera: String? {
        switch (cameraMake, cameraModel) {
        case let (make?, model?) where !model.localizedCaseInsensitiveContains(make):
            return "\(make) \(model)"
        case let (_, model?):
            return model
        case let (make?, nil):
            return make
        default:
            return nil
        }
    }

    public var totalByteSize: Int64 {
        (files ?? []).reduce(0) { $0 + $1.byteSize }
    }

    public var shortHashDisplay: String {
        if assetId.count <= 16 { return assetId }
        return String(assetId.prefix(15)) + "…"
    }
}

public struct AlbumSummary: Codable, Sendable, Identifiable, Hashable {
    public let albumId: String
    public let originLibraryId: String?
    public var title: String
    public let albumKind: AlbumKind
    public let systemSymbol: String
    public var assetCount: Int

    public var id: String { albumId }

    enum CodingKeys: String, CodingKey {
        case albumId = "album_id"
        case originLibraryId = "origin_library_id"
        case title
        case albumKind = "album_kind"
        case systemSymbol = "system_symbol"
        case assetCount = "asset_count"
    }

    public init(
        albumId: String,
        originLibraryId: String? = nil,
        title: String,
        albumKind: AlbumKind,
        systemSymbol: String,
        assetCount: Int
    ) {
        self.albumId = albumId
        self.originLibraryId = originLibraryId
        self.title = title
        self.albumKind = albumKind
        self.systemSymbol = systemSymbol
        self.assetCount = assetCount
    }
}

public struct ResourceBudget: Codable, Sendable, Hashable {
    public var memoryFootprintMb: Int
    public var externalCacheUsedMb: Int
    public var onAcPower: Bool
    public var cpuUsagePct: Double?
    public var availableMemoryPct: Double?
    public var autoTierLabel: String?

    enum CodingKeys: String, CodingKey {
        case memoryFootprintMb = "memory_footprint_mb"
        case externalCacheUsedMb = "external_cache_used_mb"
        case onAcPower = "on_ac_power"
        case cpuUsagePct = "cpu_usage_pct"
        case availableMemoryPct = "available_memory_pct"
        case autoTierLabel = "auto_tier_label"
    }

    public init(
        memoryFootprintMb: Int,
        externalCacheUsedMb: Int,
        onAcPower: Bool,
        cpuUsagePct: Double? = nil,
        availableMemoryPct: Double? = nil,
        autoTierLabel: String? = nil
    ) {
        self.memoryFootprintMb = memoryFootprintMb
        self.externalCacheUsedMb = externalCacheUsedMb
        self.onAcPower = onAcPower
        self.cpuUsagePct = cpuUsagePct
        self.availableMemoryPct = availableMemoryPct
        self.autoTierLabel = autoTierLabel
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.memoryFootprintMb = try c.decodeIfPresent(Int.self, forKey: .memoryFootprintMb) ?? 0
        self.externalCacheUsedMb = try c.decodeIfPresent(Int.self, forKey: .externalCacheUsedMb) ?? 0
        self.onAcPower = try c.decodeIfPresent(Bool.self, forKey: .onAcPower) ?? true
        self.cpuUsagePct = try c.decodeIfPresent(Double.self, forKey: .cpuUsagePct)
        self.availableMemoryPct = try c.decodeIfPresent(Double.self, forKey: .availableMemoryPct)
        self.autoTierLabel = try c.decodeIfPresent(String.self, forKey: .autoTierLabel)
    }
}

public struct BackgroundJob: Codable, Sendable, Identifiable, Hashable {
    public let jobId: String
    public let jobType: String
    public let title: String
    public var status: JobStatus
    public var schedulePolicy: JobPolicy
    public var totalItems: Int
    public var processedItems: Int
    public var failedItems: Int
    public var currentItemLabel: String
    public var updatedAt: String

    public var id: String { jobId }

    public var progress: Double {
        guard totalItems > 0 else { return status == .completed ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(processedItems) / Double(totalItems)))
    }

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case jobType = "job_type"
        case title
        case status
        case schedulePolicy = "schedule_policy"
        case totalItems = "total_items"
        case processedItems = "processed_items"
        case failedItems = "failed_items"
        case currentItemLabel = "current_item_label"
        case updatedAt = "updated_at"
    }

    public init(
        jobId: String, jobType: String, title: String, status: JobStatus,
        schedulePolicy: JobPolicy, totalItems: Int, processedItems: Int,
        failedItems: Int, currentItemLabel: String, updatedAt: String
    ) {
        self.jobId = jobId; self.jobType = jobType; self.title = title; self.status = status
        self.schedulePolicy = schedulePolicy; self.totalItems = totalItems
        self.processedItems = processedItems; self.failedItems = failedItems
        self.currentItemLabel = currentItemLabel; self.updatedAt = updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.jobId = try c.decode(String.self, forKey: .jobId)
        self.jobType = try c.decode(String.self, forKey: .jobType)
        self.title = try c.decode(String.self, forKey: .title)
        self.status = try c.decode(JobStatus.self, forKey: .status)
        self.schedulePolicy = try c.decode(JobPolicy.self, forKey: .schedulePolicy)
        self.totalItems = try c.decode(Int.self, forKey: .totalItems)
        self.processedItems = try c.decode(Int.self, forKey: .processedItems)
        self.failedItems = try c.decode(Int.self, forKey: .failedItems)
        self.currentItemLabel = try c.decodeIfPresent(String.self, forKey: .currentItemLabel) ?? ""
        self.updatedAt = try c.decode(String.self, forKey: .updatedAt)
    }
}

// MARK: - Golden Fixture Root Containers

public struct AssetsFixturePayload: Codable, Sendable, Hashable {
    public let fixtureVersion: String
    public let libraryId: String
    public let totalCount: Int
    public let items: [AssetSummary]

    enum CodingKeys: String, CodingKey {
        case fixtureVersion = "fixture_version"
        case libraryId = "library_id"
        case totalCount = "total_count"
        case items
    }
}

public struct AlbumsFixturePayload: Codable, Sendable, Hashable {
    public let fixtureVersion: String
    public let libraryId: String
    public let smartAlbums: [AlbumSummary]
    public let userAlbums: [AlbumSummary]

    enum CodingKeys: String, CodingKey {
        case fixtureVersion = "fixture_version"
        case libraryId = "library_id"
        case smartAlbums = "smart_albums"
        case userAlbums = "user_albums"
    }
}

public struct JobsFixturePayload: Codable, Sendable, Hashable {
    public let fixtureVersion: String
    public let libraryId: String
    public let globalPolicy: JobPolicy
    public let overallProgress: Double
    public let activeSummary: String
    public let resourceBudget: ResourceBudget?
    public let jobs: [BackgroundJob]

    enum CodingKeys: String, CodingKey {
        case fixtureVersion = "fixture_version"
        case libraryId = "library_id"
        case globalPolicy = "global_policy"
        case overallProgress = "overall_progress"
        case activeSummary = "active_summary"
        case resourceBudget = "resource_budget"
        case jobs
    }
}
