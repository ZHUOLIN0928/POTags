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

    // MARK: - Data Source & RPC Connection

    public var dataSourceMode: DataSourceMode = .localFolder
    public var rpcSocketPath: String = UnixSocketRPCBackend.defaultSocketPath
    public var rpcPingStatusMessage: String?
    public var rpcConnected: Bool = false

    // MARK: - Launch Phase & Scan Progress

    public var launchPhase: AppLaunchPhase = .onboarding
    public var hasCompletedInitialSetup: Bool = false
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
    public var cachedMonthBuckets: [PhotoMonthBucket] = []
    public var cachedDuplicateBuckets: [DuplicateGroupBucket] = []
    public var totalLibraryAssetCount: Int = 0
    public var totalAssetCount: Int = 0
    public var photoCount: Int = 0
    public var videoCount: Int = 0
    public var mediaCountSubtitle: String = "暂无项目"
    public var isLoadingAssets: Bool = false

    public var smartAlbums: [AlbumSummary] = []
    public var userAlbums: [AlbumSummary] = []
    public var people: [PersonCluster] = []
    public let placesState = PlacesIndexState()
    public var hiddenPeopleCount: Int = 0
    public var watchRoots: [WatchRootInfo] = []
    public var attachedLibraries: [AttachedLibraryInfo] = []
    public var gridRefreshNonce: Int = 0
    public var filterFadeNonce: Int = 0

    public var localFilePathMap: [String: String] = [:]
    public var allFilePathMap: [String: String] = [:]
    public var assetIndexById: [String: Int] = [:]

    public var lightboxAssetId: String?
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
    @ObservationIgnored var lastPrefetchRange: Range<Int> = 0..<0
    @ObservationIgnored var cachedAllAssets: [AssetSummary] = []
    @ObservationIgnored var cachedAllAssetIndexById: [String: Int] = [:]
    @ObservationIgnored var assetIdByStandardizedPath: [String: String] = [:]
    @ObservationIgnored var cachedAlbumMembers: [String: Set<String>] = [:]
    @ObservationIgnored var cachedFaceSamples: [DetectedFaceSample] = []
    @ObservationIgnored var learnedFaceMergeGroups: [Set<String>] = []

    public init() {
        self.rpcBackend = UnixSocketRPCBackend(socketPath: UnixSocketRPCBackend.defaultSocketPath)
    }

    func replaceRPCBackend(socketPath: String) {
        self.rpcBackend = UnixSocketRPCBackend(socketPath: socketPath)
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
        launchPhase == .workspace && lightboxAsset == nil && selection != .backgroundTasks && selection != .vault
    }

    public var isLightboxOpen: Bool { lightboxAsset != nil }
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
        cancelBackgroundWorkers()
        ThumbnailCache.shared.cancelAllPrefetches()

        // Reset navigation & transient state cleanly
        selection = .allPhotos
        previousNonTaskDestination = .allPhotos
        gridFilter.reset()
        searchText = ""
        lightboxAssetId = nil
        selectionState.clear()
        jobsState.ocrCheckedEmptyAssetIds.removeAll()
        daemonBridge.resetForNewLibrary()

        let effectiveName = libraryName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "我的图库"
            : libraryName.trimmingCharacters(in: .whitespacesAndNewlines)

        activeLibraryName = effectiveName
        activeLibraryDbDir = dbDir
        dataSourceMode = .localFolder

        scanProgress = 0.0
        scanStageTitle = "正在读取目录"
        scanFoundPhotos = 0
        scanFoundVideos = 0

        if rootPaths.isEmpty {
            _ = await localBackend.loadLocalDirectories(libraryName: effectiveName, dbDir: dbDir, rootPaths: [])
            let meta = await localBackend.currentLibraryMetadata()
            activeLibraryId = meta.id
            await refreshAll()
            scanProgress = 1.0
            scanStageTitle = "准备就绪"
        } else {
            withAnimation(POTagsTheme.springPage) {
                launchPhase = .scanning
            }
            scanStageTitle = "正在扫描媒体文件"
            _ = await localBackend.loadLocalDirectories(
                libraryName: effectiveName,
                dbDir: dbDir,
                rootPaths: rootPaths,
                onProgress: { [weak self] done, total, photos, videos in
                    let ratio = min(0.92, Double(done) / Double(max(1, total)) * 0.92)
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.scanProgress = max(self.scanProgress, ratio)
                        self.scanFoundPhotos = photos
                        self.scanFoundVideos = videos
                    }
                }
            )
            if Task.isCancelled { return }

            let meta = await localBackend.currentLibraryMetadata()
            activeLibraryId = meta.id
            let initialPolicy: JobPolicy = enableIdleAnalysis ? .auto : .paused
            _ = try? await localBackend.jobsSetPolicy(JobsSetPolicyParams(libraryId: activeLibraryId, policy: initialPolicy))

            scanStageTitle = "正在建立图库索引"
            await refreshAll()
            if Task.isCancelled { return }

            scanFoundPhotos = photoCount
            scanFoundVideos = videoCount
            scanProgress = 0.96

            let warmTargets = gridItems.prefix(12).compactMap { item -> (String, MediaKind)? in
                guard let path = item.filePath, item.mediaKind != .video else { return nil }
                return (path, item.mediaKind)
            }
            ThumbnailCache.shared.prefetch(items: warmTargets, maxPixelSize: thumbnailBucketPixelSize)

            scanProgress = 1.0
            scanStageTitle = "完成"
            try? await Task.sleep(for: .milliseconds(120))
        }

        if Task.isCancelled { return }
        hasCompletedInitialSetup = true
        launchPhase = .workspace
        await analysisCache.configure(directoryPath: dbDir)
        persistActiveLibrarySnapshotToRegistry()
        ensureJobTickerRunning()
        Task { await syncLocalLibraryToDaemon(rootPaths: rootPaths) }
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

    public func refreshAlbumsAndRoots() async {
        do {
            let result = try await activeClient.albumsList(AlbumsListParams(libraryId: activeLibraryId))
            if smartAlbums != result.smartAlbums { smartAlbums = result.smartAlbums }
            if userAlbums != result.userAlbums { userAlbums = result.userAlbums }
        } catch {
            toastState.show(error.localizedDescription, isError: true)
        }
        if dataSourceMode != .unixSocketRPC {
            let newRoots = await localBackend.listWatchRoots()
            let newAttached = await localBackend.listAttachedLibraries()
            let newPeople = await localBackend.listPeople()
            let newHiddenPeople = await localBackend.hiddenPeopleCount()
            let snapshot = await localBackend.allAssetSnapshot()
            applyAllAssetsSnapshot(snapshot)
            if watchRoots != newRoots { watchRoots = newRoots }
            if attachedLibraries != newAttached { attachedLibraries = newAttached }
            if people != newPeople { people = newPeople }
            if hiddenPeopleCount != newHiddenPeople { hiddenPeopleCount = newHiddenPeople }
            let totalFromRoots = newRoots.reduce(0) { $0 + $1.assetCount }
            if totalFromRoots > 0 || totalLibraryAssetCount != snapshot.assets.count {
                totalLibraryAssetCount = max(totalFromRoots, snapshot.assets.count)
            }
        } else {
            cachedAllAssets = []
            cachedAllAssetIndexById = [:]
            assetIdByStandardizedPath = [:]
            cachedAlbumMembers = [:]
            attachedLibraries = []
            allFilePathMap = [:]
            await refreshRPCRootsAndPeople()
        }
    }

    public func refreshAssets() async {
        isLoadingAssets = true
        defer { isLoadingAssets = false }

        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)

        do {
            var fetched: [AssetSummary]

            if case .person(let personId) = selection {
                fetched = dataSourceMode == .unixSocketRPC
                    ? await fetchRPCPersonAssets(personId: personId)
                    : await localBackend.assetsForPerson(personId: personId)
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
            } else {
                let albumFilterId: String? = {
                    if case .album(let id) = selection { return id }
                    return nil
                }()

                if !trimmedQuery.isEmpty {
                    let res = try await activeClient.searchQuery(
                        SearchQueryParams(libraryId: activeLibraryId, query: trimmedQuery, filters: nil, limit: 10000)
                    )
                    let hybrid = await queryDaemonHybridSearch(
                        query: trimmedQuery,
                        albumFilterId: albumFilterId,
                        existingLocalItems: res.items
                    )
                    searchHighlightState.semanticMatchedAssetIds = hybrid.semanticHitIds
                    fetched = hybrid.merged
                    if let albumFilterId {
                        let albumItems = try await fetchAllAssets(libraryId: activeLibraryId, albumId: albumFilterId)
                        let allowed = Set(albumItems.map(\.assetId))
                        fetched = fetched.filter { allowed.contains($0.assetId) }
                    }
                } else {
                    searchHighlightState.semanticMatchedAssetIds.removeAll()
                    fetched = try await fetchAllAssets(libraryId: activeLibraryId, albumId: albumFilterId)
                }
            }

            if Task.isCancelled { return }

            switch gridFilter.source {
            case .all:
                break
            case .cameraOriginal:
                fetched = fetched.filter { $0.aiProvenanceKind == .cameraOriginal || $0.aiProvenanceKind == .c2paVerified }
            case .aiGenerated:
                fetched = fetched.filter { $0.aiProvenanceKind == .aiGenerated || $0.aiProvenanceKind == .aiAssisted }
            case .offline:
                fetched = fetched.filter { !$0.isOnline }
            }

            switch gridFilter.mediaType {
            case .all:
                break
            case .photo:
                fetched = fetched.filter { $0.mediaKind == .photo }
            case .video:
                fetched = fetched.filter { $0.mediaKind == .video }
            case .livePhoto:
                fetched = fetched.filter { $0.mediaKind == .livePhoto }
            case .raw:
                let rawExts: Set<String> = ["dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef", "srw"]
                fetched = fetched.filter { rawExts.contains(ThumbnailCache.fastLowercasedExtension(of: $0.primaryFilename)) }
            }

            if gridFilter.favoritesOnly {
                fetched = fetched.filter { $0.isFavorite }
            }
            if gridFilter.hasTextOnly {
                fetched = fetched.filter { $0.hasOCRText }
            }
            if !trimmedQuery.isEmpty {
                fetched = filterAssetsByActiveSearchScope(fetched, query: trimmedQuery)
            }

            if preferences.photoSortOrder == .oldestFirst {
                fetched.reverse()
            }

            // Resolve paths BEFORE committing to state (eliminates two-phase blank-frame flash!)
            let resolvedPaths: [String: String]
            if dataSourceMode != .unixSocketRPC {
                resolvedPaths = await localBackend.resolveOnlineFilePaths(for: fetched.map(\.assetId))
            } else {
                resolvedPaths = [:]
            }
            if Task.isCancelled { return }

            var indexMap: [String: Int] = [:]
            indexMap.reserveCapacity(fetched.count)
            var pCount = 0
            var vCount = 0
            var projected: [AssetGridItem] = []
            projected.reserveCapacity(fetched.count)

            for (idx, item) in fetched.enumerated() {
                indexMap[item.assetId] = idx
                if item.mediaKind == .video { vCount += 1 } else { pCount += 1 }
                projected.append(AssetGridItem(asset: item, filePath: resolvedPaths[item.assetId]))
            }

            localFilePathMap = resolvedPaths
            assetIndexById = indexMap
            assets = fetched
            gridItems = projected
            rebuildCachedGridBuckets(assets: fetched, gridItems: projected)
            gridRefreshNonce &+= 1
            if !trimmedQuery.isEmpty || gridFilter.isActive {
                filterFadeNonce &+= 1
            }
            totalAssetCount = fetched.count
            if selection == .allPhotos && trimmedQuery.isEmpty && !gridFilter.isActive {
                totalLibraryAssetCount = fetched.count
            }
            photoCount = pCount
            videoCount = vCount
            mediaCountSubtitle = Self.formatMediaSubtitle(photos: pCount, videos: vCount)
            lastPrefetchRange = 0..<0
            rebuildSearchHighlights(query: trimmedQuery, assets: fetched)
            if let lbId = lightboxAssetId, indexMap[lbId] == nil { lightboxAssetId = nil }

            selectionState.prune(validIds: Set(indexMap.keys))
            if showInspector {
                triggerSelectedAssetDetailRefresh()
            }
        } catch {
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
