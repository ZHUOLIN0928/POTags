import Foundation
import SwiftUI
import AppKit
import POTagsCore

/// AppStore 交互动作与多选操作扩展
@MainActor
public extension AppStore {
    // MARK: - Unified Navigation & Debounced Search

    func selectDestination(_ destination: SidebarDestination) {
        if selection == destination { return }
        if destination != .backgroundTasks && destination != .vault {
            previousNonTaskDestination = destination
        }

        // P0-1 & P0-3: always clear Lightbox, Immersive mode, Inspector & hidden filters on destination switch
        lightboxAssetId = nil
        if destination != .allPhotos { pendingLightboxAssetId = nil }
        isImmersivePreview = false
        showInspector = false
        gridFilter.reset()
        searchText = ""
        searchHighlightState.clearMatches()
        applyDefaultSearchScope(for: destination)
        searchDebounceTask?.cancel()
        refreshAssetsTask?.cancel()
        refreshAssetsTask = nil
        invalidatePendingAssetRequests()
        isLoadingAssets = false
        cancelProgressiveRPCHydration()
        ThumbnailCache.shared.cancelAllPrefetches()
        selectionState.clear()
        vaultState.clearSensitiveReveals()

        // 0ms synchronous instant projection from in-memory snapshot (zero white flash!)
        let instantList: [AssetSummary]? = (dataSourceMode != .unixSocketRPC && !cachedAllAssets.isEmpty)
            ? projectAssetsLocally(for: destination)
            : nil

        // Native Finder / Apple Photos sidebar switch is immediate (0ms, no implicit spring tearing down 400 grid cells).
        selection = destination
        if let instantList {
            applyInstantAssets(instantList, paths: allFilePathMap)
        }

        if destination == .places {
            recordFeatureUsage(.mapView)
            if dataSourceMode == .unixSocketRPC {
                let libId = activeLibraryId
                Task { _ = await loadPlacesPointsRPC(libraryId: libId) }
            }
        } else if destination == .people {
            recordFeatureUsage(.peopleView)
        } else if destination == .vault {
            recordFeatureUsage(.vaultOpen)
            Task {
                await refreshVaultStatus()
                if !vaultState.status.locked {
                    await refreshVaultItems()
                }
            }
        } else if destination != .backgroundTasks {
            if instantList == nil {
                triggerAssetsRefresh()
            } else if showInspector {
                triggerSelectedAssetDetailRefresh()
            }
        }
    }

    private func projectAssetsLocally(for destination: SidebarDestination) -> [AssetSummary] {
        var result: [AssetSummary]
        switch destination {
        case .allPhotos:
            result = cachedAllAssets
        case .people, .places, .backgroundTasks, .vault:
            return assets
        case .person(let pid):
            guard let person = people.first(where: { $0.personId == pid }) else { return [] }
            let allowed = Set(person.assetIds)
            result = cachedAllAssets.filter { allowed.contains($0.assetId) }
        case .album(let albumId):
            switch albumId {
            case "smart-photos":
                result = cachedAllAssets.filter { $0.mediaKind != .video }
            case "smart-videos":
                result = cachedAllAssets.filter { $0.mediaKind == .video }
            case "smart-recent":
                result = Array(cachedAllAssets.prefix(50))
            case "smart-camera":
                result = cachedAllAssets.filter { $0.aiProvenanceKind == .cameraOriginal || $0.aiProvenanceKind == .c2paVerified }
            case "smart-ai-generated":
                result = cachedAllAssets.filter { $0.aiProvenanceKind == .aiGenerated || $0.aiProvenanceKind == .aiAssisted }
            case "smart-has-ocr":
                result = cachedAllAssets.filter { $0.hasOCRText }
            case "smart-offline":
                result = cachedAllAssets.filter { !$0.isOnline }
            case "smart-favorites":
                result = cachedAllAssets.filter { $0.isFavorite }
            case "smart-duplicates":
                result = cachedAllAssets.filter { asset in
                    asset.signals?.contains { $0.signalType == "phash" && $0.payloadJson?.objectValue?["is_duplicate"]?.boolValue == true } == true
                }
            case "smart-blurry":
                result = cachedAllAssets.filter { asset in
                    asset.signals?.contains { $0.signalType == "quality_score" && $0.payloadJson?.objectValue?["is_blurry"]?.boolValue == true } == true
                }
            case "smart-documents-receipts":
                result = cachedAllAssets.filter { asset in
                    asset.signals?.contains { $0.extractorName == "potags_privacy_guard" && $0.payloadJson?.objectValue?["is_document_or_receipt"]?.boolValue == true } == true
                }
            case "smart-qrcodes":
                result = cachedAllAssets.filter { asset in
                    asset.signals?.contains { $0.signalType == "qr_code" && $0.payloadJson?.objectValue?["has_qr_code"]?.boolValue == true } == true
                }
            case "smart-privacy-review":
                result = cachedAllAssets.filter { asset in
                    asset.signals?.contains { $0.extractorName == "potags_privacy_guard" && $0.payloadJson?.objectValue?["suggest_vault"]?.boolValue == true } == true
                }
            default:
                let members = cachedAlbumMembers[albumId] ?? []
                result = cachedAllAssets.filter { members.contains($0.assetId) }
            }
        }
        if preferences.photoSortOrder == .oldestFirst {
            result.reverse()
        }
        return result
    }

    private func applyInstantAssets(_ fetched: [AssetSummary], paths: [String: String]) {
        let (visible, offlineRows) = partitionAssetsForCurrentScope(fetched)
        var indexMap: [String: Int] = [:]
        indexMap.reserveCapacity(visible.count)
        var pCount = 0
        var vCount = 0
        var projected: [AssetGridItem] = []
        projected.reserveCapacity(visible.count)
        var localPaths: [String: String] = [:]
        localPaths.reserveCapacity(visible.count)

        let previewDirectory = dataSourceMode == .unixSocketRPC ? activeLibraryDbDir : nil
        for (idx, item) in visible.enumerated() {
            indexMap[item.assetId] = idx
            if item.mediaKind == .video { vCount += 1 } else { pCount += 1 }
            let path: String? = item.isOnline
                ? (paths[item.assetId]
                    ?? item.primaryAbsPath.map { POTagsDaemonPaths.standardizeFile($0) }
                    ?? daemonBridge.daemonAbsPathByAssetId[item.assetId])
                : nil
            if let path { localPaths[item.assetId] = path }
            projected.append(AssetGridItem(asset: item, filePath: path, previewDirectory: previewDirectory))
        }

        localFilePathMap = localPaths
        assetIndexById = indexMap
        assets = visible
        gridItems = projected
        offlineItemsInCurrentScope = offlineRows
        rebuildCachedGridBuckets(assets: visible, gridItems: projected)
        totalAssetCount = visible.count
        photoCount = pCount
        videoCount = vCount
        mediaCountSubtitle = AppStore.formatMediaSubtitle(photos: pCount, videos: vCount)
        lastPrefetchRange = 0..<0
        if let lbId = lightboxAssetId, indexMap[lbId] == nil { lightboxAssetId = nil }
    }

    func returnFromBackgroundTasks() {
        selectDestination(previousNonTaskDestination)
    }

    func scheduleSearchRefresh() {
        searchDebounceTask?.cancel()
        refreshAssetsTask?.cancel()
        deepSearchTask?.cancel()
        searchDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            await self?.refreshAssets()
        }
    }

    func triggerAssetsRefresh() {
        searchDebounceTask?.cancel()
        refreshAssetsTask?.cancel()
        deepSearchTask?.cancel()
        refreshAssetsTask = Task { [weak self] in
            await self?.refreshAssets()
        }
    }

    // MARK: - Multi-Selection & Keyboard Navigation

    func handleGridSelection(assetId: String, commandPressed: Bool, shiftPressed: Bool) {
        if shiftPressed {
            selectionState.selectRange(
                to: assetId,
                orderedIds: assets.map(\.assetId),
                indexMap: assetIndexById
            )
        } else if commandPressed {
            selectionState.toggle(assetId)
        } else {
            selectionState.selectSingle(assetId)
        }
        if showInspector {
            triggerSelectedAssetDetailRefresh()
        }
    }

    func selectAllGridAssets() {
        selectionState.selectAll(orderedIds: assets.map(\.assetId))
        if showInspector {
            triggerSelectedAssetDetailRefresh()
        }
    }

    func moveSelection(delta: Int) {
        guard !assets.isEmpty else { return }
        let targetIdx: Int
        if let currentId = selectionState.primarySelectedAssetId, let idx = assetIndexById[currentId] {
            targetIdx = max(0, min(assets.count - 1, idx + delta))
        } else {
            targetIdx = delta >= 0 ? 0 : assets.count - 1
        }
        let targetId = assets[targetIdx].assetId
        if selectionState.isMultiSelectMode {
            selectionState.selectSingle(targetId)
        } else {
            selectionState.focusSingle(targetId)
        }
        if showInspector {
            triggerSelectedAssetDetailRefresh()
        }
    }

    func openLightbox(assetId: String) {
        guard assetIndexById[assetId] != nil else { return }
        recordFeatureUsage(.heroLightbox)
        ThumbnailCache.shared.cancelAllPrefetches()
        prefetchLightboxNeighbors(around: assetId)
        withAnimation(POTagsTheme.springEmerge) {
            lightboxAssetId = assetId
        }
        // Focus for inspector AFTER setting lightboxAssetId (no grid scroll jump, no multi-select checkbox!)
        selectionState.focusSingle(assetId)
        autoFocusInspectorIfSearchMatchedSidebar(assetId: assetId)
        if showInspector {
            triggerSelectedAssetDetailRefresh()
        }
    }

    func closeLightbox() {
        guard lightboxAssetId != nil else { return }
        withAnimation(POTagsTheme.springRecede) {
            isImmersivePreview = false
            showInspector = false
            lightboxAssetId = nil
        }
        Task { @MainActor in
            if let window = NSApp.keyWindow ?? NSApp.mainWindow,
               window.styleMask.contains(.fullScreen) {
                window.toggleFullScreen(nil)
            }
        }
    }

    /// 单击照片画布：仅切换沉浸式隐藏/显示界面控件（窗口态与全屏态严格独立，绝不误退系统全屏）
    func toggleImmersivePreview() {
        withAnimation(POTagsTheme.springEmerge) {
            isImmersivePreview.toggle()
        }
    }

    /// 点击右上角全屏/退出全屏按钮：延后至下一 RunLoop 帧安全切换 macOS 系统全屏
    /// - 进入全屏：同步进入全屏沉浸态（纯图无控件，悬停右上角现极简缩小键；单击画面只显隐控件不退全屏）
    /// - 退出全屏：退回窗口正常大图态
    func toggleSystemFullscreenPreview() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        let isCurrentlyFS = window.styleMask.contains(.fullScreen)
        if isCurrentlyFS {
            withAnimation(POTagsTheme.springRecede) {
                isImmersivePreview = false
            }
        } else {
            withAnimation(POTagsTheme.springEmerge) {
                isImmersivePreview = true
            }
        }
        Task { @MainActor [weak window] in
            guard let window else { return }
            window.toggleFullScreen(nil)
        }
    }

    func handleWindowFullScreenChange(isFullScreen: Bool) {
        if isSystemFullScreen != isFullScreen {
            isSystemFullScreen = isFullScreen
        }
        if !isFullScreen && isImmersivePreview {
            withAnimation(POTagsTheme.springRecede) {
                isImmersivePreview = false
            }
        }
    }

    func dispatchLightboxZoom(_ action: LightboxZoomAction) {
        lightboxZoomCommand = LightboxZoomCommand(nonce: lightboxZoomCommand.nonce + 1, action: action)
    }

    func navigateLightbox(delta: Int) {
        guard let currentId = lightboxAssetId,
              let idx = assetIndexById[currentId] else { return }
        let nextIdx = idx + delta
        guard nextIdx >= 0 && nextIdx < assets.count else { return }
        let nextId = assets[nextIdx].assetId
        // Update direction synchronously BEFORE animation transaction so reversals never collide
        lightboxDirection = delta >= 0 ? 1 : -1
        lightboxNavNonce += 1
        lightboxAssetId = nextId
        selectionState.focusSingle(nextId)
        prefetchLightboxNeighbors(around: nextId)
        autoFocusInspectorIfSearchMatchedSidebar(assetId: nextId)
        if showInspector {
            triggerSelectedAssetDetailRefresh()
        }
    }

    func applySortOrderChange() {
        guard launchPhase == .workspace else { return }
        if dataSourceMode != .unixSocketRPC, !cachedAllAssets.isEmpty, let dest = selection,
           dest != .backgroundTasks && dest != .people && searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !gridFilter.isActive {
            let projected = projectAssetsLocally(for: dest)
            applyInstantAssets(projected, paths: allFilePathMap)
        } else {
            triggerAssetsRefresh()
        }
    }

    // MARK: - Delta Prefetch Helpers

    func prefetchAround(assetId: String) {
        guard let idx = assetIndexById[assetId] else { return }
        let start = max(0, idx - 4)
        let end = min(gridItems.count, idx + 20)
        let newRange = start..<end
        if lastPrefetchRange.lowerBound <= newRange.lowerBound && lastPrefetchRange.upperBound >= newRange.upperBound {
            return
        }
        let oldRange = lastPrefetchRange
        lastPrefetchRange = newRange

        var batch: [(String, MediaKind)] = []
        batch.reserveCapacity(end - start)
        for i in start..<end where !oldRange.contains(i) {
            let item = gridItems[i]
            if let path = item.thumbnailPath ?? item.filePath ?? fastPreviewPath(for: item.assetId) {
                batch.append((path, item.mediaKind))
            }
        }
        guard !batch.isEmpty else { return }
        ThumbnailCache.shared.prefetch(items: batch, maxPixelSize: thumbnailBucketPixelSize)
    }

    func prefetchLightboxNeighbors(around assetId: String) {
        guard let idx = assetIndexById[assetId] else { return }
        let neighborIndices = [idx + 1, idx - 1, idx + 2, idx - 2].filter { $0 >= 0 && $0 < gridItems.count }
        var photoBatch: [(String, MediaKind)] = []
        var videoBatch: [(String, MediaKind)] = []
        for nIdx in neighborIndices {
            let item = gridItems[nIdx]
            guard let path = item.filePath ?? item.thumbnailPath ?? fastPreviewPath(for: item.assetId) else { continue }
            if item.mediaKind == .video {
                videoBatch.append((path, item.mediaKind))
            } else {
                photoBatch.append((path, item.mediaKind))
            }
        }
        if !photoBatch.isEmpty {
            ThumbnailCache.shared.prefetch(items: photoBatch, maxPixelSize: preferences.lightboxQuality.maxPixelSize)
        }
        if !videoBatch.isEmpty {
            ThumbnailCache.shared.prefetch(items: videoBatch, maxPixelSize: 512)
        }
    }

    /// 一次性同步全库内存快照与 O(1) 反向索引（资产 ID 索引 + 标准化路径反查索引）
    func applyAllAssetsSnapshot(_ snapshot: (assets: [AssetSummary], paths: [String: String], albumMembers: [String: Set<String>])) {
        cachedAllAssets = snapshot.assets
        cachedAlbumMembers = snapshot.albumMembers

        var allIdx: [String: Int] = [:]
        allIdx.reserveCapacity(snapshot.assets.count)
        for (i, a) in snapshot.assets.enumerated() {
            allIdx[a.assetId] = i
        }
        cachedAllAssetIndexById = allIdx

        if allFilePathMap != snapshot.paths {
            allFilePathMap = snapshot.paths
            var reversePaths: [String: String] = [:]
            reversePaths.reserveCapacity(snapshot.paths.count)
            for (aid, p) in snapshot.paths {
                reversePaths[p] = aid
                let std = (p as NSString).standardizingPath
                if std != p { reversePaths[std] = aid }
            }
            assetIdByStandardizedPath = reversePaths
        }
        placesState.rebuild(from: snapshot.assets.filter(\.isOnline), pathMap: snapshot.paths)
        reconcileSidebarCountsForOnlineOnly()
    }

    func rebuildCachedGridBuckets(assets: [AssetSummary], gridItems: [AssetGridItem]) {
        AppStore.ensureMonthGroupingObserver(for: self)
        if preferences.groupByMonth {
            cachedMonthBuckets = PhotoMonthBucket.build(assets: assets, gridItems: gridItems)
        } else if !cachedMonthBuckets.isEmpty {
            cachedMonthBuckets = []
        }
        if selection == .album("smart-duplicates") {
            cachedDuplicateBuckets = DuplicateGroupBucket.build(from: assets, gridItems: gridItems)
        } else if !cachedDuplicateBuckets.isEmpty {
            cachedDuplicateBuckets = []
        }
    }

    static func ensureMonthGroupingObserver(for store: AppStore) {
        MonthGroupingObserverRegistry.ensureObserving(store)
    }

    func triggerSelectedAssetDetailRefresh() {
        detailRefreshTask?.cancel()
        guard let targetId = selectionState.primarySelectedAssetId else {
            selectionState.selectedAssetDetail = nil
            selectionState.detailLoadingAssetId = nil
            return
        }
        selectionState.detailLoadingAssetId = targetId
        detailRefreshTask = Task { [weak self] in
            guard let self else { return }
            do {
                let baseDetail = try await self.activeClient.assetsDetail(AssetsDetailParams(assetId: targetId))
                guard !Task.isCancelled, self.selectionState.primarySelectedAssetId == targetId else { return }
                let detail = await self.hydrateDaemonSignalsIfNeeded(for: baseDetail.asset, baseDetail: baseDetail)
                guard !Task.isCancelled, self.selectionState.primarySelectedAssetId == targetId else { return }
                self.selectionState.selectedAssetDetail = detail
                self.selectionState.detailLoadingAssetId = nil
            } catch {
                guard !Task.isCancelled, self.selectionState.primarySelectedAssetId == targetId else { return }
                self.selectionState.selectedAssetDetail = nil
                self.selectionState.detailLoadingAssetId = nil
            }
        }
    }
}

@MainActor
private enum MonthGroupingObserverRegistry {
    private final class WeakStoreBox {
        weak var store: AppStore?
        init(_ store: AppStore) { self.store = store }
    }

    private static var observedStores: [ObjectIdentifier: WeakStoreBox] = [:]

    static func ensureObserving(_ store: AppStore) {
        let key = ObjectIdentifier(store)
        if observedStores[key]?.store === store { return }
        observedStores = observedStores.filter { $0.value.store != nil }
        observedStores[key] = WeakStoreBox(store)
        register(store)
    }

    private static func register(_ store: AppStore) {
        withObservationTracking {
            _ = store.preferences.groupByMonth
        } onChange: { [weak store] in
            Task { @MainActor [weak store] in
                guard let store else { return }
                store.rebuildCachedGridBuckets(assets: store.assets, gridItems: store.gridItems)
                register(store)
            }
        }
    }
}
