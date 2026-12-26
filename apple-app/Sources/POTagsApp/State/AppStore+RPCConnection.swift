import Foundation
import POTagsCore

@MainActor
extension AppStore {
    struct SourceIdentity: Equatable {
        let library: String
        let mode: DataSourceMode
        let socket: ObjectIdentifier
    }

    var currentSource: SourceIdentity {
        SourceIdentity(library: activeLibraryId, mode: dataSourceMode, socket: ObjectIdentifier(rpcBackend))
    }
}

@MainActor
public extension AppStore {
    func refreshAlbumsAndRoots() async {
        let source = currentSource
        do {
            let result = try await activeClient.albumsList(AlbumsListParams(libraryId: activeLibraryId))
            guard currentSource == source, !Task.isCancelled else { return }
            if smartAlbums != result.smartAlbums { smartAlbums = result.smartAlbums }
            if userAlbums != result.userAlbums { userAlbums = result.userAlbums }
        } catch {
            guard currentSource == source, !Task.isCancelled else { return }
            toastState.show(error.localizedDescription, isError: true)
        }
        if dataSourceMode != .unixSocketRPC {
            let newRoots = await localBackend.listWatchRoots()
            let newAttached = await localBackend.listAttachedLibraries()
            let newPeople = await localBackend.listPeople()
            let newHiddenPeople = await localBackend.hiddenPeopleCount()
            let snapshot = await localBackend.allAssetSnapshot()
            guard currentSource == source, !Task.isCancelled else { return }
            if watchRoots != newRoots { watchRoots = newRoots }
            if attachedLibraries != newAttached { attachedLibraries = newAttached }
            let usedDaemonPeople = shouldUseDaemonPeopleAuthority ? await syncDaemonPeopleToWorkspace() : false
            if !usedDaemonPeople {
                if people != newPeople { people = newPeople }
                if hiddenPeopleCount != newHiddenPeople { hiddenPeopleCount = newHiddenPeople }
            }
            applyAllAssetsSnapshot(snapshot)
            let onlineTotal = OfflineAssetPartitioner.onlineOnlyLibraryCount(roots: newRoots, snapshotAssets: snapshot.assets)
            if totalLibraryAssetCount != onlineTotal {
                totalLibraryAssetCount = onlineTotal
            }
        } else {
            await refreshRPCRootsAndPeople()
        }
    }

    /// Probe an independent candidate. A failed probe, an empty database or an
    /// edited address must never redirect operations on the open library.
    func testAndSwitchToUnixSocketRPC(switchImmediately: Bool) async -> (Bool, String) {
        let path = rpcSocketPath
        let candidate = UnixSocketRPCBackend(socketPath: path)
        let original = rpcBackend
        let libraryID = activeLibraryId
        let mode = dataSourceMode
        do {
            let ping = try await candidate.systemPing()
            let message = "已连接 · v\(ping.engineVersion)"
            guard switchImmediately else { return (true, "服务可用 · v\(ping.engineVersion)") }

            let listing = try await candidate.libraryList()
            let target = try DaemonLibraryBinding(ping: ping, listing: listing)
            guard !Task.isCancelled, rpcSocketPath == path, original === rpcBackend,
                  libraryID == activeLibraryId, mode == dataSourceMode else {
                return (false, "连接目标已改变，请重试")
            }
            guard !vaultState.isBusy, vaultState.isLocked else {
                return (false, "请先锁定私密保险箱")
            }

            clearPreviousLibraryForRPC()
            bindRPCBackend(candidate)
            activeLibraryId = target.library.libraryId
            activeLibraryName = target.library.name
            activeLibraryDbDir = target.directory
            daemonBridge.daemonLibraryId = target.library.libraryId
            daemonBridge.daemonDbPath = target.databasePath
            daemonBridge.daemonSocketPath = path
            daemonBridge.coremlCircuitTrips = ping.coremlCircuitTrips ?? 0
            dataSourceMode = .unixSocketRPC
            rpcConnected = true
            rpcPingStatusMessage = message
            await subscribeToDaemonEvents()
            await refreshAll()
            guard rpcBackend === candidate, dataSourceMode == .unixSocketRPC else {
                return (false, "已切换资源库")
            }
            showToast("已连接「\(target.library.name)」")
            return (true, message)
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// Clear derived state before the first await of the new session. In
    /// particular, never let an old original path take precedence over RPC.
    func clearPreviousLibraryForRPC() {
        cancelBackgroundWorkers()
        scanTask?.cancel()
        scanTask = nil
        deepSearchTask?.cancel()
        deepSearchTask = nil
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        refreshAssetsTask?.cancel()
        refreshAssetsTask = nil
        detailRefreshTask?.cancel()
        detailRefreshTask = nil
        daemonStartTask?.cancel()
        daemonStartTask = nil
        syncLocalToDaemonTask?.cancel()
        syncLocalToDaemonTask = nil
        ThumbnailCache.shared.cancelAllPrefetches()
        selection = .allPhotos
        previousNonTaskDestination = .allPhotos
        gridFilter.reset()
        searchText = ""
        lightboxAssetId = nil
        selectionState.clear()
        searchHighlightState.clearMatches()
        searchHighlightState.ocrBlocksByAssetId.removeAll()
        jobsState.ocrCheckedEmptyAssetIds.removeAll()
        jobsState.logs = []
        jobsState.status = JobsState().status
        daemonBridge.resetForNewLibrary()
        vaultState.clearUnlockedData()
        vaultState.pendingMoveAssetIds = []
        vaultState.status = VaultStatusResult()
        cachedFaceSamples = []
        learnedFaceMergeGroups = []
        assets = []
        gridItems = []
        offlineItemsInCurrentScope = []
        localFilePathMap = [:]
        assetIndexById = [:]
        cachedMonthBuckets = []
        cachedDuplicateBuckets = []
        watchRoots = []
        people = []
        hiddenPeopleCount = 0
        smartAlbums = []
        userAlbums = []
        attachedLibraries = []
        totalLibraryAssetCount = 0
        totalAssetCount = 0
        photoCount = 0
        videoCount = 0
        mediaCountSubtitle = Self.formatMediaSubtitle(photos: 0, videos: 0)
        applyAllAssetsSnapshot((assets: [], paths: [:], albumMembers: [:]))
    }
}
