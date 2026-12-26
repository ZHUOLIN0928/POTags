import Foundation
import SwiftUI
import AppKit
import POTagsCore

@MainActor
@Observable
public final class AppStore {
    // MARK: - Decoupled Backend Services (Non-Observed)

    @ObservationIgnored public let localBackend = LocalInteractiveBackend()
    @ObservationIgnored public let ocrService = VisionOCRService()
    @ObservationIgnored public let faceService = VisionFaceService()
    @ObservationIgnored public let analysisCache = LocalAnalysisCacheStore()
    @ObservationIgnored public let daemonProcess = DaemonProcessController()
    @ObservationIgnored public let libraryRegistry = LibraryRegistryStore()
    @ObservationIgnored public let lutManager = LUTCatalogManager()
    @ObservationIgnored public private(set) var rpcBackend: UnixSocketRPCBackend

    // MARK: - Isolated Sub-Stores (Minimal Observation Blast Radius)

    @ObservationIgnored public let preferences = AppPreferences()
    @ObservationIgnored public let selectionState = SelectionState()
    @ObservationIgnored public let toastState = ToastState()
    @ObservationIgnored public let jobsState = JobsState()
    @ObservationIgnored public let searchHighlightState = SearchHighlightState()
    @ObservationIgnored public let daemonBridge = DaemonBridgeState()
    @ObservationIgnored public let vaultState = VaultState()
    @ObservationIgnored public let lutState = LUTState()
    @ObservationIgnored public let modelDownloads = ModelDownloadManager()
    @ObservationIgnored public let performancePrefs = PerformancePreferences()
    @ObservationIgnored public let cloudState = CloudUpdateState()

    // MARK: - Data Source & RPC Connection

    public var dataSourceMode: DataSourceMode = .localFolder
    public var rpcSocketPath: String = UnixSocketRPCBackend.defaultSocketPath
    public var rpcPingStatusMessage: String?
    public var rpcConnected: Bool = false

    // MARK: - Launch Phase & Scan Progress

    public var launchPhase: AppLaunchPhase = .onboarding
    public var hasCompletedInitialSetup: Bool = false
    public var isInitialScanning: Bool = false
    @ObservationIgnored private var lastStreamScanRefreshAt: CFAbsoluteTime = 0
    public var scanProgress: Double = 0.0
    public var scanStageTitle: String = "准备扫描"
    public var scanFoundPhotos: Int = 0
    public var scanFoundVideos: Int = 0

    public var capabilityPacks: [CapabilityPackOption] = [
        CapabilityPackOption(id: "pack-siglip2", title: "语义搜索", subtitle: "", sizeLabel: "380 MB", isSelected: false),
        CapabilityPackOption(id: "pack-similarity", title: "相似照片整理", subtitle: "", sizeLabel: "95 MB", isSelected: false)
    ]

    public var externalModelDir: String { get { preferences.externalModelDir } set { preferences.externalModelDir = newValue } }
    public var enableIdleAnalysis: Bool { get { preferences.enableIdleAnalysis } set { preferences.enableIdleAnalysis = newValue } }
    public var enableAIProvenance: Bool { get { preferences.enableAIProvenance } set { preferences.enableAIProvenance = newValue } }
    public var enableXMPSidecar: Bool { get { preferences.enableXMPSidecar } set { preferences.enableXMPSidecar = newValue } }
    public var enableMCPServer: Bool = false

    // MARK: - Navigation, Filtering & Gallery Projection

    public var selection: SidebarDestination? = .allPhotos
    public var previousNonTaskDestination: SidebarDestination = .allPhotos
    public var searchText: String = ""
    public var gridFilter: GridFilterCriteria = GridFilterCriteria()
    public var gridItemSize: Double {
        get { preferences.gridItemSize }
        set { preferences.gridItemSize = newValue }
    }
    public var showInspector: Bool = false
    public var searchFocusTrigger: Int = 0

    public var activeLibraryId: String = "lib-0001-main"
    public var activeLibraryName: String = "我的图库"
    public var activeLibraryDbDir: String = POTagsFormatters.defaultLibraryDirectory()
    public var knownLibraries: [KnownLibraryRecord] = []
    public var startupLibraryIssue: String?
    public var showLibraryManagerSheet: Bool = false

    public var assets: [AssetSummary] = []
    public var gridItems: [AssetGridItem] = []
    public var offlineItemsInCurrentScope: [OfflineAssetRowItem] = []
    public var cachedMonthBuckets: [PhotoMonthBucket] = []
    public var cachedDuplicateBuckets: [DuplicateGroupBucket] = []
    public var totalLibraryAssetCount: Int = 0
    public var totalAssetCount: Int = 0
    public var photoCount: Int = 0
    public var videoCount: Int = 0
    public var mediaCountSubtitle: String = "暂无项目"
    @ObservationIgnored private var assetRequest: UInt64 = 0
    var currentAssetRequest: UInt64 { assetRequest }
    func invalidatePendingAssetRequests() { assetRequest &+= 1 }
    public var isLoadingAssets: Bool = false

    public var smartAlbums: [AlbumSummary] = []
    public var userAlbums: [AlbumSummary] = []
    public var people: [PersonCluster] = [] {
        didSet { peopleVersion &+= 1 }
    }
    @ObservationIgnored private var peopleVersion: Int = 0
    @ObservationIgnored private var peopleByAssetIdVersion: Int = -1
    @ObservationIgnored private var peopleByAssetIdCache: [String: [PersonCluster]] = [:]
    @ObservationIgnored private var peopleByNameCache: [String: PersonCluster] = [:]
    public let placesState = PlacesIndexState()
    public var hiddenPeopleCount: Int = 0
    public var watchRoots: [WatchRootInfo] = []
    public var attachedLibraries: [AttachedLibraryInfo] = []
    public var gridRefreshNonce: Int = 0
    public var filterFadeNonce: Int = 0

    public var localFilePathMap: [String: String] = [:]
    public var allFilePathMap: [String: String] = [:]
    public var assetIndexById: [String: Int] = [:]

    public var lightboxAssetId: String? {
        didSet {
            if oldValue != lightboxAssetId { daemonBridge.videoSeekCommand.cancel() }
        }
    }
    @ObservationIgnored public var pendingLightboxAssetId: String? = nil
    @ObservationIgnored var inFlightFavoriteAssetIds: Set<String> = []
    public var lightboxDirection: Int = 1
    public var lightboxNavNonce: Int = 0
    public var isImmersivePreview: Bool = false
    public var isSystemFullScreen: Bool = false
    public var lightboxZoomCommand: LightboxZoomCommand = LightboxZoomCommand()
    public var isFaceDetectionRunning: Bool = false

    // MARK: - Modal Sheets

    var presentedLibraryTool: LibraryTool?
    public var showExportSheet: Bool = false
    public var exportInitialTab: Int = 0
    public var showMergeSheet: Bool = false
    public var showRemapSheet: Bool = false
    public var showNewAlbumSheet: Bool = false
    public var showPersonReviewSheet: Bool = false
    public var personReviewTargetId: String?
    public var showRestartOnboardingConfirm: Bool = false
    public var addToAlbumTargetAssetIds: [String] = []

    // MARK: - Internal Task Handles (Never Observed)

    @ObservationIgnored var autoOCRTask: Task<Void, Never>?
    @ObservationIgnored var faceDetectTask: Task<Void, Never>?
    @ObservationIgnored var qualityDedupTask: Task<Void, Never>?
    @ObservationIgnored var thumbPrewarmTask: Task<Void, Never>?
    @ObservationIgnored var jobTickerTask: Task<Void, Never>?
    @ObservationIgnored var scanTask: Task<Void, Never>?
    @ObservationIgnored var refreshAssetsTask: Task<Void, Never>?
    @ObservationIgnored var detailRefreshTask: Task<Void, Never>?
    @ObservationIgnored var searchDebounceTask: Task<Void, Never>?
    @ObservationIgnored var deepSearchTask: Task<Void, Never>?
    @ObservationIgnored var daemonStartTask: Task<Bool, Never>?
    @ObservationIgnored var syncLocalToDaemonTask: Task<Void, Never>?
    @ObservationIgnored var lastPrefetchRange: Range<Int> = 0..<0
    @ObservationIgnored var cachedAllAssets: [AssetSummary] = []
    @ObservationIgnored var cachedAllAssetIndexById: [String: Int] = [:]
    @ObservationIgnored var assetIdByStandardizedPath: [String: String] = [:]
    @ObservationIgnored var cachedAlbumMembers: [String: Set<String>] = [:]
    @ObservationIgnored var cachedFaceSamples: [DetectedFaceSample] = []
    @ObservationIgnored var learnedFaceMergeGroups: [Set<String>] = []
    @ObservationIgnored var rejectedFaceAssetPairs: Set<String> = []

    public init() {
        self.rpcBackend = UnixSocketRPCBackend(socketPath: UnixSocketRPCBackend.defaultSocketPath)
        self.modelDownloads.onPackDownloadCompleted = { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.handleModelConfigurationChanged()
            }
        }
        self.daemonProcess.onUnexpectedTermination = { [weak self] exitCode in
            guard let self else { return }
            self.rpcConnected = false
            self.daemonBridge.isEventStreamSubscribed = false
            self.daemonBridge.lastDaemonError = "本地引擎异常退出（代码 \(exitCode)）"
            self.showToast("本地引擎异常退出（代码 \(exitCode)），请检查设置或重启服务", isError: true)
        }
    }

    func replaceRPCBackend(socketPath: String) {
        let previous = self.rpcBackend
        self.daemonBridge.isEventStreamSubscribed = false
        self.rpcBackend = UnixSocketRPCBackend(socketPath: socketPath)
        Task { await previous.closeTransport() }
    }

    func bindRPCBackend(_ backend: UnixSocketRPCBackend) {
        let previous = self.rpcBackend
        self.daemonBridge.isEventStreamSubscribed = false
        rpcBackend = backend
        if previous !== backend { Task { await previous.closeTransport() } }
    }

    public var activeClient: any POTagsBackendClient {
        switch dataSourceMode {
        case .localFolder, .goldenFixtures:
            return localBackend
        case .unixSocketRPC:
            return rpcBackend
        }
    }

    public var canSearchCurrentView: Bool {
        launchPhase == .workspace && lightboxAssetId == nil && selection != .backgroundTasks && selection != .vault
    }

    public var isLightboxOpen: Bool { lightboxAssetId != nil }

    public func peopleForAsset(_ assetId: String) -> [PersonCluster] {
        _ = people
        rebuildPeopleIndexesIfNeeded()
        return peopleByAssetIdCache[assetId] ?? []
    }

    public func personByName(_ name: String) -> PersonCluster? {
        _ = people
        rebuildPeopleIndexesIfNeeded()
        return peopleByNameCache[name]
    }

    private func rebuildPeopleIndexesIfNeeded() {
        guard peopleByAssetIdVersion != peopleVersion else { return }
        peopleByAssetIdVersion = peopleVersion
        var byAsset: [String: [PersonCluster]] = [:]
        var byName: [String: PersonCluster] = [:]
        byName.reserveCapacity(people.count)
        for cluster in people {
            if byName[cluster.name] == nil { byName[cluster.name] = cluster }
            var ids = Set(cluster.assetIds)
            ids.formUnion(cluster.faceRectsByAssetId.keys)
            for assetId in ids { byAsset[assetId, default: []].append(cluster) }
        }
        for (assetId, list) in byAsset where list.count > 1 {
            byAsset[assetId] = list.sorted { lhs, rhs in
                let lx = lhs.faceRectsByAssetId[assetId]?.x ?? 1.0
                let rx = rhs.faceRectsByAssetId[assetId]?.x ?? 1.0
                if abs(lx - rx) > 0.01 { return lx < rx }
                return lhs.photoCount > rhs.photoCount
            }
        }
        peopleByAssetIdCache = byAsset
        peopleByNameCache = byName
    }
    public var isViewingUserAlbum: Bool {
        guard case .album(let id) = selection else { return false }
        return userAlbums.contains(where: { $0.albumId == id })
    }
    public var activeUserAlbumId: String? {
        guard case .album(let id) = selection, userAlbums.contains(where: { $0.albumId == id }) else { return nil }
        return id
    }

    public var currentHeaderTitle: String {
        switch selection ?? .allPhotos {
        case .allPhotos:
            return activeLibraryName
        case .people:
            return "人物"
        case .places:
            return "地点"
        case .person(let pid):
            return people.first(where: { $0.personId == pid })?.name ?? "人物"
        case .backgroundTasks:
            return "后台活动"
        case .vault:
            return "私密保险箱"
        case .album(let albumId):
            if let smart = smartAlbums.first(where: { $0.albumId == albumId }) {
                return smart.title
            }
            if let user = userAlbums.first(where: { $0.albumId == albumId }) {
                return user.title
            }
            return activeLibraryName
        }
    }

    public var selectedAsset: AssetSummary? {
        if let lb = lightboxAsset {
            return lb
        }
        guard let id = selectionState.primarySelectedAssetId else { return nil }
        if let idx = assetIndexById[id], idx < assets.count {
            return assets[idx]
        }
        return selectionState.validDetail(for: id)?.asset
    }

    public var lightboxAsset: AssetSummary? {
        guard let id = lightboxAssetId,
              let idx = assetIndexById[id],
              idx < assets.count else { return nil }
        return assets[idx]
    }

    public var thumbnailBucketPixelSize: Int {
        gridItemSize > 205 ? 512 : 360
    }

    // MARK: - Library Scan Entry & Reset

    public func startLibraryScanAndEnter(
        libraryName: String,
        dbDir: String,
        rootPaths: [String]
    ) async {
        clearPreviousLibraryForRPC()
        isLoadingAssets = true
        defer { isLoadingAssets = false }

        let effectiveName = libraryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "我的图库"
            : libraryName.trimmingCharacters(in: .whitespacesAndNewlines)

        activeLibraryName = effectiveName
        activeLibraryDbDir = dbDir

        scanProgress = 0.0
        scanStageTitle = "正在连接本地引擎"
        scanFoundPhotos = 0
        scanFoundVideos = 0

        // 默认单一事实源：优先启动并绑定 Rust potagsd（.unixSocketRPC），避免双写与重复全盘扫描
        if await tryConnectAndBindDaemonForWorkspace(
            libraryName: effectiveName,
            dbDir: dbDir,
            rootPaths: rootPaths
        ) {
            scanFoundPhotos = photoCount
            scanFoundVideos = videoCount
            scanProgress = 1.0
            scanStageTitle = "完成"
            isInitialScanning = false
            return
        }

        // 回退路径：仅在 potagsd 不可用或启动失败时启用本地预览引擎
        dataSourceMode = .localFolder
        scanStageTitle = "正在读取目录"

        if rootPaths.isEmpty {
            _ = await localBackend.loadLocalDirectories(libraryName: effectiveName, dbDir: dbDir, rootPaths: [])
            let meta = await localBackend.currentLibraryMetadata()
            activeLibraryId = meta.id
            await refreshAll()
            scanProgress = 1.0
            scanStageTitle = "准备就绪"
        } else {
            // 零等待建库：立刻进入图库主界面，边扫边看（最新拍摄优先流式呈现）
            isInitialScanning = true
            hasCompletedInitialSetup = true
            scanStageTitle = "正在扫描媒体文件"
            lastStreamScanRefreshAt = 0
            withAnimation(POTagsTheme.springPage) {
                launchPhase = .workspace
            }
            _ = await localBackend.loadLocalDirectories(
                libraryName: effectiveName,
                dbDir: dbDir,
                rootPaths: rootPaths,
                onBatchReady: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.isInitialScanning else { return }
                        let now = CFAbsoluteTimeGetCurrent()
                        guard now - self.lastStreamScanRefreshAt >= 0.45 else { return }
                        self.lastStreamScanRefreshAt = now
                        let meta = await self.localBackend.currentLibraryMetadata()
                        self.activeLibraryId = meta.id
                        await self.refreshAll()
                    }
                },
                onProgress: { [weak self] done, total, photos, videos in
                    let ratio = min(0.95, Double(done) / Double(max(1, total)) * 0.95)
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.scanProgress = max(self.scanProgress, ratio)
                        self.scanFoundPhotos = photos
                        self.scanFoundVideos = videos
                    }
                }
            )
            if Task.isCancelled {
                isInitialScanning = false
                return
            }

            let meta = await localBackend.currentLibraryMetadata()
            activeLibraryId = meta.id
            let initialPolicy: JobPolicy = enableIdleAnalysis ? .auto : .paused
            _ = try? await localBackend.jobsSetPolicy(JobsSetPolicyParams(libraryId: activeLibraryId, policy: initialPolicy))

            scanStageTitle = "正在建立图库索引"
            await refreshAll()
            if Task.isCancelled {
                isInitialScanning = false
                return
            }

            scanFoundPhotos = photoCount
            scanFoundVideos = videoCount
            scanProgress = 1.0
            scanStageTitle = "完成"
            isInitialScanning = false

            let warmTargets = gridItems.prefix(12).compactMap { item -> (String, MediaKind)? in
                guard let path = item.filePath, item.mediaKind != .video else { return nil }
                return (path, item.mediaKind)
            }
            ThumbnailCache.shared.prefetch(items: warmTargets, maxPixelSize: thumbnailBucketPixelSize)
        }

        if Task.isCancelled { return }
        hasCompletedInitialSetup = true
        launchPhase = .workspace
        await analysisCache.configure(directoryPath: dbDir)
        persistActiveLibrarySnapshotToRegistry()
        ensureJobTickerRunning()
        syncLocalToDaemonTask?.cancel()
        syncLocalToDaemonTask = Task { await syncLocalLibraryToDaemon(rootPaths: rootPaths) }
        if dataSourceMode == .localFolder && !assets.isEmpty {
            showSuccessToast("导入照片目录已完成 · 共 \(assets.count) 项")
            Task { await restorePersistedUserTags() }
            startBackgroundAppleGeocoding()
            startBackgroundThumbnailPrewarm()
            if preferences.enableFaceRecognition { startBackgroundFaceDetection() }
            if preferences.enableQualityAndDedup { startBackgroundQualityAndDedup() }
            if preferences.enableIdleAnalysis && preferences.enableAutoOCR { startBackgroundAutoOCR() }
        }
        if !rootPaths.isEmpty && assets.isEmpty {
            toastState.show("所选目录未发现支持的照片或视频", isError: false)
        }
    }

    public func skipOnboarding() async {
        if hasCompletedInitialSetup {
            launchPhase = .workspace
            return
        }
        await startLibraryScanAndEnter(
            libraryName: activeLibraryName,
            dbDir: activeLibraryDbDir,
            rootPaths: []
        )
    }

    public func finishOnboardingWithoutRescan(libraryName: String) async {
        let trimmed = libraryName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { activeLibraryName = trimmed }
        hasCompletedInitialSetup = true
        launchPhase = .workspace
        persistActiveLibrarySnapshotToRegistry()
        await syncIdleAnalysisPreference()
    }

    // MARK: - Core Queries

    public func refreshAll() async {
        guard await bindWorkspaceIfNeeded() else { return }
        await restoreClockProjection(refreshVisible: false)
        await refreshAlbumsAndRoots()
        await refreshAssets()
        await refreshJobs()
    }

    public func refreshAssets() async {
        let source = currentSource
        assetRequest &+= 1
        let request = assetRequest
        @MainActor func isCurrent() -> Bool { !Task.isCancelled && source == currentSource && request == assetRequest }
        isLoadingAssets = true
        defer { if request == assetRequest { isLoadingAssets = false } }

        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            if case .person(let personId) = selection {
                deepSearchTask?.cancel()
                searchHighlightState.isDeepSearching = false
                var fetched = await fetchUnifiedPersonAssets(personId: personId)
                guard isCurrent() else { return }
                if !trimmedQuery.isEmpty {
                    let q = trimmedQuery.lowercased()
                    fetched = fetched.filter { asset in
                        asset.primaryFilename.lowercased().contains(q)
                            || (asset.ocrTextSummary?.lowercased().contains(q) ?? false)
                            || (asset.locationLabel?.lowercased().contains(q) ?? false)
                            || (asset.displayCamera?.lowercased().contains(q) ?? false)
                            || asset.aiProvenanceKind.displayName.lowercased().contains(q)
                    }
                }
                let filtered = applyGridFiltersAndScope(fetched, allowedAlbumIds: nil, trimmedQuery: trimmedQuery)
                await commitProjectedAssets(filtered, trimmedQuery: trimmedQuery, isCurrent: isCurrent, bumpGridNonce: true)
            } else {
                let albumFilterId: String? = {
                    if case .album(let id) = selection { return id }
                    return nil
                }()

                if !trimmedQuery.isEmpty {
                    try await executePhasedSearch(
                        query: trimmedQuery,
                        albumFilterId: albumFilterId,
                        requestToken: request,
                        source: source,
                        isCurrent: isCurrent
                    )
                } else {
                    deepSearchTask?.cancel()
                    searchHighlightState.isDeepSearching = false
                    searchHighlightState.semanticMatchedAssetIds.removeAll()
                    searchHighlightState.matchMetaByAssetId.removeAll()
                    if dataSourceMode == .unixSocketRPC {
                        try await fetchAssetsProgressiveRPC(
                            libraryId: activeLibraryId,
                            albumId: albumFilterId,
                            requestToken: request,
                            source: source,
                            isCurrent: isCurrent
                        )
                    } else {
                        let fetched = try await fetchAllAssets(libraryId: activeLibraryId, albumId: albumFilterId)
                        guard isCurrent() else { return }
                        let filtered = applyGridFiltersAndScope(fetched, allowedAlbumIds: nil, trimmedQuery: "")
                        await commitProjectedAssets(filtered, trimmedQuery: "", isCurrent: isCurrent, bumpGridNonce: true)
                    }
                }
            }
        } catch {
            guard isCurrent() else { return }
            toastState.show(error.localizedDescription, isError: true)
        }
    }

    static func formatMediaSubtitle(photos: Int, videos: Int) -> String {
        if photos == 0 && videos == 0 { return "暂无项目" }
        if videos == 0 { return "\(photos) 张照片" }
        if photos == 0 { return "\(videos) 个视频" }
        return "\(photos) 张照片 · \(videos) 个视频"
    }
    public func showToast(_ message: String, isError: Bool = false) { toastState.show(message, isError: isError) }
}
