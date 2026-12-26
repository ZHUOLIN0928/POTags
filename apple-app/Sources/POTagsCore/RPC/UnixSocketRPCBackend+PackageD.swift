import Foundation

/// 包 D 向后兼容 RPC 扩展：资源库发现/目录管理、资产/相簿/人物全量写操作与单任务控制
public extension UnixSocketRPCBackend {
    // MARK: - Library Discovery & Watch Roots (Package D 9.3)

    func libraryList() async throws -> LibraryListResult {
        try await callRaw(methodName: PackageDRPCMethodName.libraryList.rawValue, params: EmptyParams())
    }

    func libraryListRoots(_ params: LibraryListRootsParams) async throws -> LibraryListRootsResult {
        try await callRaw(methodName: PackageDRPCMethodName.libraryListRoots.rawValue, params: params)
    }

    func libraryRemoveRoot(_ params: LibraryRemoveRootParams) async throws -> LibraryRemoveRootResult {
        try await callRaw(methodName: PackageDRPCMethodName.libraryRemoveRoot.rawValue, params: params)
    }

    func libraryClearIndex(_ params: LibraryClearIndexParams) async throws -> LibraryClearIndexResult {
        try await callRaw(methodName: "library.clear_index", params: params)
    }

    func libraryRescanRoot(_ params: LibraryRescanRootParams) async throws -> LibraryRescanRootResult {
        try await callRaw(methodName: PackageDRPCMethodName.libraryRescanRoot.rawValue, params: params)
    }

    // MARK: - Asset & Album Mutations (Package D 9.1)

    func assetsUpdate(_ params: AssetsUpdateParams) async throws -> AssetsUpdateResult {
        try await callRaw(methodName: PackageDRPCMethodName.assetsUpdate.rawValue, params: params)
    }

    func assetsTrash(_ params: AssetsBatchIdsParams) async throws -> AssetsTrashResult {
        try await callRaw(methodName: PackageDRPCMethodName.assetsTrash.rawValue, params: params)
    }

    func assetsRestore(_ params: AssetsBatchIdsParams) async throws -> AssetsRestoreResult {
        try await callRaw(methodName: PackageDRPCMethodName.assetsRestore.rawValue, params: params)
    }

    func albumsCreate(_ params: AlbumsCreateParams) async throws -> AlbumSummary {
        try await callRaw(methodName: PackageDRPCMethodName.albumsCreate.rawValue, params: params)
    }

    func albumsRename(_ params: AlbumsRenameParams) async throws -> AlbumsRenameResult {
        try await callRaw(methodName: PackageDRPCMethodName.albumsRename.rawValue, params: params)
    }

    func albumsDelete(_ params: AlbumsDeleteParams) async throws -> AlbumsDeleteResult {
        try await callRaw(methodName: PackageDRPCMethodName.albumsDelete.rawValue, params: params)
    }

    func albumsAddAssets(_ params: AlbumsModifyAssetsParams) async throws -> AlbumsAddAssetsResult {
        try await callRaw(methodName: PackageDRPCMethodName.albumsAddAssets.rawValue, params: params)
    }

    func albumsRemoveAssets(_ params: AlbumsModifyAssetsParams) async throws -> AlbumsRemoveAssetsResult {
        try await callRaw(methodName: PackageDRPCMethodName.albumsRemoveAssets.rawValue, params: params)
    }

    // MARK: - People Operations (Package D 9.2)

    func peopleList(_ params: PeopleListParams) async throws -> PeopleListResult {
        try await callRaw(methodName: PackageDRPCMethodName.peopleList.rawValue, params: params)
    }

    func peopleAssets(_ params: PeopleAssetsParams) async throws -> AssetsListResult {
        try await callRaw(methodName: PackageDRPCMethodName.peopleAssets.rawValue, params: params)
    }

    func peopleUpdate(_ params: PeopleUpdateParams) async throws -> JSONValue {
        try await callRaw(methodName: PackageDRPCMethodName.peopleUpdate.rawValue, params: params)
    }

    func peopleReviewCandidates(_ params: PeopleReviewCandidatesParams) async throws -> PeopleReviewCandidatesResult {
        try await callRaw(methodName: "people.review_candidates", params: params)
    }

    func peopleReviewDecision(_ params: PeopleReviewDecisionParams) async throws -> PeopleReviewDecisionResult {
        try await callRaw(methodName: "people.review_decision", params: params)
    }

    // MARK: - Single-Job Control (Package D 9.1)

    func jobsTogglePause(_ params: JobIdParams) async throws -> JobMutationResult {
        try await callRaw(methodName: PackageDRPCMethodName.jobsTogglePause.rawValue, params: params)
    }

    func jobsRetry(_ params: JobIdParams) async throws -> JobMutationResult {
        try await callRaw(methodName: PackageDRPCMethodName.jobsRetry.rawValue, params: params)
    }

    func jobsReanalyze(_ params: JobsReanalyzeParams) async throws -> JobsReanalyzeResult {
        try await callRaw(methodName: PackageDRPCMethodName.jobsReanalyze.rawValue, params: params)
    }

    func jobsSetPerformance(_ params: JobsPerformanceConfigParams) async throws -> JobsPerformanceConfigParams {
        try await callRaw(methodName: "jobs.set_performance", params: params)
    }

    // MARK: - Places Points

    func placesPoints(_ params: PlacesPointsParams) async throws -> PlacesPointsResult {
        try await callRaw(methodName: "places.points", params: params)
    }
}

public struct JobsReanalyzeParams: Codable, Sendable, Equatable {
    public let libraryId: String
    public let jobType: String
    public let forceAll: Bool

    public init(libraryId: String, jobType: String = "semantic_embed", forceAll: Bool = true) {
        self.libraryId = libraryId
        self.jobType = jobType
        self.forceAll = forceAll
    }

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case jobType = "job_type"
        case forceAll = "force_all"
    }
}

public struct JobsReanalyzeResult: Codable, Sendable, Equatable {
    public let jobId: String
    public let jobType: String
    public let forceAll: Bool
    public let onlineTotal: Int
    public let clearedCapabilities: Int
    public let status: String

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case jobType = "job_type"
        case forceAll = "force_all"
        case onlineTotal = "online_total"
        case clearedCapabilities = "cleared_capabilities"
        case status
    }
}

public struct JobsPerformanceConfigParams: Codable, Sendable, Equatable {
    public let maxMemoryMb: Int
    public let workerConcurrency: Int
    public let idleThresholdSecs: Double
    public let idleRequireAcPower: Bool
    public let idleMaxCpuPct: Double
    public let modelTtlSecs: Int
    public let modelDir: String?
    public let enableYolox: Bool?
    public let enableFaces: Bool?
    public let enableSiglip2: Bool?
    public let enableNsfw: Bool?
    public let modelsStatus: DaemonModelsStatus?

    public init(
        maxMemoryMb: Int,
        workerConcurrency: Int,
        idleThresholdSecs: Double,
        idleRequireAcPower: Bool,
        idleMaxCpuPct: Double,
        modelTtlSecs: Int,
        modelDir: String? = nil,
        enableYolox: Bool? = nil,
        enableFaces: Bool? = nil,
        enableSiglip2: Bool? = nil,
        enableNsfw: Bool? = nil,
        modelsStatus: DaemonModelsStatus? = nil
    ) {
        self.maxMemoryMb = maxMemoryMb
        self.workerConcurrency = workerConcurrency
        self.idleThresholdSecs = idleThresholdSecs
        self.idleRequireAcPower = idleRequireAcPower
        self.idleMaxCpuPct = idleMaxCpuPct
        self.modelTtlSecs = modelTtlSecs
        self.modelDir = modelDir
        self.enableYolox = enableYolox
        self.enableFaces = enableFaces
        self.enableSiglip2 = enableSiglip2
        self.enableNsfw = enableNsfw
        self.modelsStatus = modelsStatus
    }

    enum CodingKeys: String, CodingKey {
        case maxMemoryMb = "max_memory_mb"
        case workerConcurrency = "worker_concurrency"
        case idleThresholdSecs = "idle_threshold_secs"
        case idleRequireAcPower = "idle_require_ac_power"
        case idleMaxCpuPct = "idle_max_cpu_pct"
        case modelTtlSecs = "model_ttl_secs"
        case modelDir = "model_dir"
        case enableYolox = "enable_yolox"
        case enableFaces = "enable_faces"
        case enableSiglip2 = "enable_siglip2"
        case enableNsfw = "enable_nsfw"
        case modelsStatus = "models_status"
    }
}

public struct LibraryClearIndexParams: Codable, Sendable, Equatable {
    public let libraryId: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
    }

    public init(libraryId: String) {
        self.libraryId = libraryId
    }
}

public struct LibraryClearIndexResult: Codable, Sendable, Equatable {
    public let libraryId: String
    public let removedRoots: Int
    public let removedAssets: Int
    public let clearedJobs: Int

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case removedRoots = "removed_roots"
        case removedAssets = "removed_assets"
        case clearedJobs = "cleared_jobs"
    }
}
