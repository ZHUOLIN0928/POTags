// POTAGS-GATE-ALLOW-LINES: 700 | reason: 冻结契约的共享 Codable 模型需保持同文件字段映射一致
import Foundation

// MARK: - Enums aligned with code/contracts/db/schema_v1.sql & protocol_v1.json

public enum MediaKind: String, Codable, Sendable, CaseIterable, Hashable {
    case photo
    case video
    case livePhoto = "live_photo"

    public var displayName: String {
        switch self {
        case .photo: return "照片"
        case .video: return "视频"
        case .livePhoto: return "实况照片"
        }
    }

    public var systemSymbol: String {
        switch self {
        case .photo: return "photo"
        case .video: return "video"
        case .livePhoto: return "livephoto"
        }
    }
}

public enum HashState: String, Codable, Sendable, CaseIterable, Hashable {
    case pending
    case verified
    case missing
    case conflict

    public var displayName: String {
        switch self {
        case .pending: return "待补算 BLAKE3"
        case .verified: return "BLAKE3 已校验"
        case .missing: return "文件缺失"
        case .conflict: return "哈希冲突"
        }
    }
}

public enum AIProvenanceKind: String, Codable, Sendable, CaseIterable, Hashable {
    case cameraOriginal = "camera_original"
    case c2paVerified = "c2pa_verified"
    case aiGenerated = "ai_generated"
    case aiAssisted = "ai_assisted"
    case unknown

    public var displayName: String {
        switch self {
        case .cameraOriginal: return "相机原片"
        case .c2paVerified: return "C2PA 凭证"
        case .aiGenerated: return "AI 生成"
        case .aiAssisted: return "AI 辅助 / 后期"
        case .unknown: return "待识别"
        }
    }

    public var systemSymbol: String {
        switch self {
        case .cameraOriginal: return "camera"
        case .c2paVerified: return "checkmark.seal"
        case .aiGenerated: return "sparkles"
        case .aiAssisted: return "wand.and.stars"
        case .unknown: return "questionmark.circle"
        }
    }
}

public enum FileRole: String, Codable, Sendable, CaseIterable, Hashable {
    case primary
    case liveVideo = "live_video"
    case raw
    case xmpSidecar = "xmp_sidecar"

    public var displayName: String {
        switch self {
        case .primary: return "主文件"
        case .liveVideo: return "实况视频"
        case .raw: return "RAW 负片"
        case .xmpSidecar: return "XMP 伴随文件"
        }
    }
}

public enum AlbumKind: String, Codable, Sendable, CaseIterable, Hashable {
    case smartCategory = "smart_category"
    case userManual = "user_manual"
    case smartSaved = "smart_saved"
}

public enum JobPolicy: String, Codable, Sendable, CaseIterable, Hashable {
    case paused
    case idleOnly = "idle_only"
    case auto
    case immediate

    public var displayName: String {
        switch self {
        case .paused: return "已暂停"
        case .idleOnly: return "仅空闲时运行"
        case .auto: return "自动（按系统负载智能调节）"
        case .immediate: return "立即全力处理"
        }
    }

    public var shortLabel: String {
        switch self {
        case .paused: return "暂停"
        case .idleOnly: return "空闲时"
        case .auto: return "自动"
        case .immediate: return "全力"
        }
    }
}

public enum JobStatus: String, Codable, Sendable, CaseIterable, Hashable {
    case queued, running, paused, completed, failed

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        let raw = try c.decode(String.self)
        if raw == "cancelled" || raw == "canceled" { self = .paused; return }
        guard let value = JobStatus(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unknown JobStatus: \(raw)")
        }
        self = value
    }

    public var displayName: String {
        switch self {
        case .queued: return "排队中"
        case .running: return "运行中"
        case .paused: return "已暂停"
        case .completed: return "已完成"
        case .failed: return "失败"
        }
    }
}

public enum ExportMode: String, Codable, Sendable, CaseIterable, Hashable {
    case filesOnly = "files_only"
    case embedMetadata = "embed_metadata"
    case bundleWithIndex = "bundle_with_index"
    case encryptedArchive = "encrypted_archive"

    public var title: String {
        switch self {
        case .filesOnly: return "仅复制原片"
        case .embedMetadata: return "元数据写回导出"
        case .bundleWithIndex: return "原片 + 索引完整包"
        case .encryptedArchive: return "云盘加密归档"
        }
    }

    public var subtitle: String {
        switch self {
        case .filesOnly:
            return "无损复制所选原图与实况伴随文件，不动原库目录。"
        case .embedMetadata:
            return "导出原片并生成 .xmp 伴随文件（或可选写回 EXIF），包含标签、OCR 与 AI 来源。"
        case .bundleWithIndex:
            return "自包含打包选中原片与轻量 SQLite 子库，便于跨设备完整迁移。"
        case .encryptedArchive:
            return "使用 Argon2id + XChaCha20-Poly1305 认证加密原片与索引，安全上传云盘并可一键解密恢复。"
        }
    }

    public var systemSymbol: String {
        switch self {
        case .filesOnly: return "doc.on.doc"
        case .embedMetadata: return "tag"
        case .bundleWithIndex: return "shippingbox"
        case .encryptedArchive: return "lock.shield"
        }
    }
}

// MARK: - Generic JSON Value for Contract payload_json

public enum JSONValue: Codable, Sendable, Hashable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int.self) {
            self = .number(Double(intValue))
        } else if let doubleValue = try? container.decode(Double.self) {
            self = .number(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([JSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: JSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSONValue"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .number(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .null: try container.encodeNil()
        }
    }

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    public var objectValue: [String: JSONValue]? {
        if case .object(let dict) = self { return dict }
        return nil
    }

    public var arrayValue: [JSONValue]? {
        if case .array(let arr) = self { return arr }
        return nil
    }

    public var prettyDescription: String {
        switch self {
        case .string(let v): return v
        case .number(let v):
            if v.rounded() == v { return String(Int(v)) }
            return String(format: "%.2f", v)
        case .bool(let v): return v ? "是" : "否"
        case .null: return "—"
        case .array(let arr): return arr.map(\.prettyDescription).joined(separator: "、")
        case .object(let obj):
            return obj.sorted(by: { $0.key < $1.key })
                .map { "\($0.key): \($0.value.prettyDescription)" }
                .joined(separator: " · ")
        }
    }
}

// MARK: - Core Domain Entities (Exact Match to Contracts & Golden Fixtures)

public struct FileInstance: Codable, Sendable, Identifiable, Hashable {
    public let fileId: String
    public let relPath: String
    public let role: FileRole
    public let mimeType: String
    public let byteSize: Int64
    public var hashState: HashState
    public let rootId: String?
    public let rootAbsPath: String?
    public let absPath: String?
    public let isOnline: Bool?

    public var id: String { fileId }

    enum CodingKeys: String, CodingKey {
        case fileId = "file_id"
        case relPath = "rel_path"
        case role
        case mimeType = "mime_type"
        case byteSize = "byte_size"
        case hashState = "hash_state"
        case rootId = "root_id"
        case rootAbsPath = "root_abs_path"
        case absPath = "abs_path"
        case isOnline = "is_online"
    }

    public init(
        fileId: String,
        relPath: String,
        role: FileRole,
        mimeType: String,
        byteSize: Int64,
        hashState: HashState,
        rootId: String? = nil,
        rootAbsPath: String? = nil,
        absPath: String? = nil,
        isOnline: Bool? = nil
    ) {
        self.fileId = fileId
        self.relPath = relPath
        self.role = role
        self.mimeType = mimeType
        self.byteSize = byteSize
        self.hashState = hashState
        self.rootId = rootId
        self.rootAbsPath = rootAbsPath
        self.absPath = absPath
        self.isOnline = isOnline
    }
}

public struct AssetSignal: Codable, Sendable, Identifiable, Hashable {
    public let signalId: String?
    public let signalType: String
    public let extractorName: String
    public let extractorVersion: String?
    public let confidence: Double?
    public let textSummary: String?
    public let payloadJson: JSONValue?

    public var id: String {
        signalId ?? "\(signalType)::\(extractorName)::\(textSummary ?? "")"
    }

    enum CodingKeys: String, CodingKey {
        case signalId = "signal_id"
        case signalType = "signal_type"
        case extractorName = "extractor_name"
        case extractorVersion = "extractor_version"
        case confidence
        case textSummary = "text_summary"
        case payloadJson = "payload_json"
    }

    public init(
        signalId: String? = nil,
        signalType: String,
        extractorName: String,
        extractorVersion: String? = nil,
        confidence: Double? = nil,
        textSummary: String? = nil,
        payloadJson: JSONValue? = nil
    ) {
        self.signalId = signalId
        self.signalType = signalType
        self.extractorName = extractorName
        self.extractorVersion = extractorVersion
        self.confidence = confidence
        self.textSummary = textSummary
        self.payloadJson = payloadJson
    }
}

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
