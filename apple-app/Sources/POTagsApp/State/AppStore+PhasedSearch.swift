import Foundation
import SwiftUI
import POTagsCore

/// 异步分批搜索与动态匹配度权重优先级融合引擎：
/// - 第 1 批（Fast，<20ms）：立即返回本地词法/元数据 + 后端 `phase="fast"` 精确命中并秒出首屏；
/// - 第 2 批（Deep，异步无阻塞）：后台追补 SigLIP2 开放语义、个人原型与模糊容错，按动态匹配度分数平滑合入，不倒序、不闪烁。
@MainActor
extension AppStore {
    func executePhasedSearch(
        query trimmedQuery: String,
        albumFilterId: String?,
        requestToken: UInt64,
        source: AppStore.SourceIdentity,
        isCurrent: @escaping @MainActor () -> Bool
    ) async throws {
        deepSearchTask?.cancel()
        deepSearchTask = nil
        searchHighlightState.isDeepSearching = false
        searchHighlightState.matchMetaByAssetId.removeAll()
        daemonBridge.matchedVideoSegmentsByAssetId.removeAll()

        let filters = buildDaemonSearchFilters(albumFilterId: albumFilterId)
        var allowedAlbumIds: Set<String>? = nil
        if let albumFilterId {
            let albumItems = try await fetchAllAssets(libraryId: activeLibraryId, albumId: albumFilterId)
            guard isCurrent() else { return }
            allowedAlbumIds = Set(albumItems.map(\.assetId))
        }

        // ── Batch 1: 极速词法 / 精确文件名 / 人物 / 相机 / 标签（毫秒级直出） ──
        var batch1Items: [AssetSummary] = []
        var shouldRunDeep = false

        if dataSourceMode == .unixSocketRPC {
            let fastRes = try await rpcBackend.searchQuery(
                SearchQueryParams(libraryId: activeLibraryId, query: trimmedQuery, filters: filters, limit: 240, phase: "fast")
            )
            guard isCurrent() else { return }
            batch1Items = fastRes.items
            recordMatchMetadata(from: fastRes.items)
            shouldRunDeep = fastRes.hasMorePhases ?? true
        } else {
            // 本地模式先毫秒级出本地结果，并并发查后端 fast 阶段（人名/相机/FTS5），绝不阻塞等 SigLIP2
            let localRes = try await localBackend.searchQuery(
                SearchQueryParams(libraryId: activeLibraryId, query: trimmedQuery, filters: nil, limit: 10000)
            )
            guard isCurrent() else { return }
            batch1Items = localRes.items
            if rpcConnected, let libId = daemonBridge.daemonLibraryId {
                let fastDaemon = await queryDaemonSearchPhase(
                    query: trimmedQuery,
                    libraryId: libId,
                    filters: filters,
                    phase: "fast",
                    limit: 160
                )
                guard isCurrent() else { return }
                recordMatchMetadata(from: fastDaemon.items)
                batch1Items = mergeRankedSearchItems(
                    primary: batch1Items,
                    secondary: fastDaemon.items,
                    localScoreFloor: 0.92
                )
                shouldRunDeep = fastDaemon.hasMorePhases
            }
        }

        let filteredBatch1 = applyGridFiltersAndScope(
            batch1Items,
            allowedAlbumIds: allowedAlbumIds,
            trimmedQuery: trimmedQuery
        )
        await commitProjectedAssets(
            filteredBatch1,
            trimmedQuery: trimmedQuery,
            isCurrent: isCurrent,
            bumpGridNonce: true
        )

        // ── Batch 2: 异步深度语义 + 个人原型 + 模糊容错（脱离主搜索阻塞，完成后按动态匹配度重排合入） ──
        let scope = searchHighlightState.scope
        let scopeWantsDeep = scope == .all || scope == .semantic || scope == .object || scope == .text
        let deepLibId = dataSourceMode == .unixSocketRPC ? activeLibraryId : daemonBridge.daemonLibraryId
        guard shouldRunDeep, scopeWantsDeep, rpcConnected, let libId = deepLibId else {
            return
        }

        searchHighlightState.isDeepSearching = true
        let baseItemsSnapshot = batch1Items
        let capturedAllowed = allowedAlbumIds
        deepSearchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.currentAssetRequest == requestToken {
                    self.searchHighlightState.isDeepSearching = false
                }
            }
            let deepRes: (items: [AssetSummary], hasMorePhases: Bool)
            if self.dataSourceMode == .unixSocketRPC {
                guard let res = try? await self.rpcBackend.searchQuery(
                    SearchQueryParams(libraryId: libId, query: trimmedQuery, filters: filters, limit: 240, phase: "deep")
                ) else { return }
                guard !Task.isCancelled, self.currentSource == source, self.currentAssetRequest == requestToken else { return }
                deepRes = (res.items, false)
            } else {
                deepRes = await self.queryDaemonSearchPhase(
                    query: trimmedQuery,
                    libraryId: libId,
                    filters: filters,
                    phase: "deep",
                    limit: 180
                )
                guard !Task.isCancelled, self.currentSource == source, self.currentAssetRequest == requestToken else { return }
            }

            guard !deepRes.items.isEmpty else { return }
            self.recordMatchMetadata(from: deepRes.items)
            let mergedAll = self.mergeRankedSearchItems(
                primary: baseItemsSnapshot,
                secondary: deepRes.items,
                localScoreFloor: 0.90
            )
            let filteredFinal = self.applyGridFiltersAndScope(
                mergedAll,
                allowedAlbumIds: capturedAllowed,
                trimmedQuery: trimmedQuery
            )
            // 深度检索可补回同一视频的时间点或新的脱机条目，即使可见顺序完全没有变。
            let partitionedFinal = OfflineAssetPartitioner.partition(
                filteredFinal,
                isolateOffline: self.shouldIsolateOfflineInCurrentView
            )
            let visibleUnchanged = partitionedFinal.online.elementsEqual(self.assets, by: { new, old in
                new.assetId == old.assetId && new.matchedSegments == old.matchedSegments
                    && new.matchedSegment == old.matchedSegment
            })
            let offlineUnchanged = partitionedFinal.offline.elementsEqual(self.offlineItemsInCurrentScope, by: { $0.assetId == $1.assetId })
            if visibleUnchanged && offlineUnchanged {
                return
            }
            await self.commitProjectedAssets(
                filteredFinal,
                trimmedQuery: trimmedQuery,
                isCurrent: { [weak self] in
                    guard let self else { return false }
                    return !Task.isCancelled && self.currentSource == source && self.currentAssetRequest == requestToken
                },
                bumpGridNonce: false
            )
        }
    }

    private func buildDaemonSearchFilters(albumFilterId: String?) -> SearchFilters? {
        if albumFilterId == "smart-videos" || gridFilter.mediaType == .video {
            return SearchFilters(mediaKind: .video)
        }
        if albumFilterId == "smart-photos" || gridFilter.mediaType == .photo {
            return SearchFilters(mediaKind: .photo)
        }
        return nil
    }

    private func recordMatchMetadata(from items: [AssetSummary]) {
        for item in items {
            if let meta = item.matchMeta {
                searchHighlightState.matchMetaByAssetId[item.assetId] = meta
                if meta.channels.contains("semantic") || meta.channels.contains("personal") {
                    searchHighlightState.semanticMatchedAssetIds.insert(item.assetId)
                }
            }
            if let seg = item.matchedSegment {
                daemonBridge.matchedVideoSegmentsByAssetId[item.assetId] = seg
            }
        }
    }

    /// 本地模式下按阶段向 `potagsd` 发起检索并将后端命中的资产高效映射回本地资产（优先 O(1) 路径/唯一文件名映射，避免 N+1 RPC）。
    func queryDaemonSearchPhase(
        query: String,
        libraryId: String,
        filters: SearchFilters?,
        phase: String,
        limit: Int
    ) async -> (items: [AssetSummary], hasMorePhases: Bool) {
        guard let rpcResult = try? await rpcBackend.searchQuery(
            SearchQueryParams(libraryId: libraryId, query: query, filters: filters, limit: limit, phase: phase)
        ) else {
            return ([], false)
        }
        let hasMore = rpcResult.hasMorePhases ?? false
        guard !rpcResult.items.isEmpty else {
            return ([], hasMore)
        }

        var localByFilename: [String: [AssetSummary]] = [:]
        for asset in cachedAllAssets {
            localByFilename[asset.primaryFilename.lowercased(), default: []].append(asset)
        }

        var mapped: [AssetSummary] = []
        mapped.reserveCapacity(rpcResult.items.count)
        for rpcItem in rpcResult.items {
            guard var localAsset = await resolveLocalAsset(forDaemonItem: rpcItem, localByFilename: localByFilename) else {
                continue
            }
            localAsset.matchMeta = rpcItem.matchMeta
            localAsset.matchedSegment = rpcItem.matchedSegment
            // Publish metadata only after the caller has checked the request and library.
            localAsset.matchedSegments = rpcItem.matchedSegments
            mapped.append(localAsset)
        }
        return (mapped, hasMore)
    }

    /// 动态匹配度权重合并：合并第 1 批与第 2 批命中项，双批共同命中获共振加分，按综合匹配度降序稳定排序。
    func mergeRankedSearchItems(
        primary: [AssetSummary],
        secondary: [AssetSummary],
        localScoreFloor: Double
    ) -> [AssetSummary] {
        var scoreById: [String: Double] = [:]
        var itemById: [String: AssetSummary] = [:]
        var orderRank: [String: Int] = [:]

        for (idx, item) in primary.enumerated() {
            let baseScore = item.matchMeta?.score ?? (localScoreFloor / (1.0 + Double(idx) * 0.03))
            scoreById[item.assetId] = baseScore
            itemById[item.assetId] = item
            orderRank[item.assetId] = idx
        }
        for (idx, item) in secondary.enumerated() {
            let addScore = item.matchMeta?.score ?? (0.72 / (1.0 + Double(idx) * 0.03))
            if let existing = scoreById[item.assetId] {
                // Preserve the local identity and file mapping while adopting daemon timing.
                if item.mediaKind == .video, item.matchedSegment != nil || item.matchedSegments != nil {
                    itemById[item.assetId]?.matchedSegment = item.matchedSegment
                    itemById[item.assetId]?.matchedSegments = item.matchedSegments
                }
                // 双阶段共振：同时命中词法与语义的照片获得明显加分并合并通道标签
                scoreById[item.assetId] = max(existing, addScore) + 0.28 * min(existing, addScore)
                if let newMeta = item.matchMeta {
                    let oldMeta = searchHighlightState.matchMetaByAssetId[item.assetId]
                    var mergedChannels = oldMeta?.channels ?? []
                    for ch in newMeta.channels where !mergedChannels.contains(ch) {
                        mergedChannels.append(ch)
                    }
                    let combinedMeta = SearchMatchMeta(
                        score: scoreById[item.assetId] ?? newMeta.score,
                        primaryChannel: oldMeta?.primaryChannel ?? newMeta.primaryChannel,
                        channels: mergedChannels
                    )
                    searchHighlightState.matchMetaByAssetId[item.assetId] = combinedMeta
                }
            } else {
                scoreById[item.assetId] = addScore
                itemById[item.assetId] = item
                orderRank[item.assetId] = primary.count + idx
            }
        }

        return itemById.values.sorted { a, b in
            let sa = scoreById[a.assetId] ?? 0
            let sb = scoreById[b.assetId] ?? 0
            if abs(sa - sb) > 0.0001 { return sa > sb }
            return (orderRank[a.assetId] ?? 0) < (orderRank[b.assetId] ?? 0)
        }
    }

    func applyGridFiltersAndScope(
        _ input: [AssetSummary],
        allowedAlbumIds: Set<String>?,
        trimmedQuery: String
    ) -> [AssetSummary] {
        var fetched = input
        if let allowedAlbumIds {
            fetched = fetched.filter { allowedAlbumIds.contains($0.assetId) }
        }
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
        } else if preferences.photoSortOrder == .oldestFirst {
            // 仅在非搜索浏览态应用时间正/倒序；搜索态严格保持相关性优先级排序！
            fetched.reverse()
        }
        return fetched
    }

    func commitProjectedAssets(
        _ fetched: [AssetSummary],
        trimmedQuery: String,
        isCurrent: @escaping @MainActor () -> Bool,
        bumpGridNonce: Bool,
        reportedTotalCount: Int? = nil
    ) async {
        let (visible, offlineRows) = partitionAssetsForCurrentScope(fetched)
        var resolvedPaths: [String: String]
        if dataSourceMode != .unixSocketRPC {
            resolvedPaths = await localBackend.resolveOnlineFilePaths(for: visible.map(\.assetId))
        } else {
            recordPrimaryAbsPaths(from: visible)
            resolvedPaths = [:]
            resolvedPaths.reserveCapacity(visible.count)
            for item in visible where item.isOnline {
                if let raw = item.primaryAbsPath, !raw.isEmpty {
                    resolvedPaths[item.assetId] = POTagsDaemonPaths.standardizeFile(raw)
                } else if let cached = daemonBridge.daemonAbsPathByAssetId[item.assetId] {
                    resolvedPaths[item.assetId] = cached
                }
            }
        }
        guard isCurrent() else { return }

        var indexMap: [String: Int] = [:]
        indexMap.reserveCapacity(visible.count)
        var pCount = 0
        var vCount = 0
        var projected: [AssetGridItem] = []
        projected.reserveCapacity(visible.count)

        let previewDirectory = dataSourceMode == .unixSocketRPC ? activeLibraryDbDir : nil
        for (idx, item) in visible.enumerated() {
            indexMap[item.assetId] = idx
            if item.mediaKind == .video { vCount += 1 } else { pCount += 1 }
            projected.append(AssetGridItem(asset: item, filePath: resolvedPaths[item.assetId], previewDirectory: previewDirectory))
        }

        localFilePathMap = resolvedPaths
        assetIndexById = indexMap
        assets = visible
        gridItems = projected
        offlineItemsInCurrentScope = offlineRows
        rebuildCachedGridBuckets(assets: visible, gridItems: projected)
        if bumpGridNonce {
            gridRefreshNonce &+= 1
            if !trimmedQuery.isEmpty || gridFilter.isActive {
                filterFadeNonce &+= 1
            }
        }
        totalAssetCount = visible.count
        if selection == .allPhotos && trimmedQuery.isEmpty && !gridFilter.isActive {
            totalLibraryAssetCount = max(visible.count, reportedTotalCount ?? 0)
            if dataSourceMode == .unixSocketRPC {
                applyAllAssetsSnapshot((assets: fetched, paths: resolvedPaths, albumMembers: [:]))
            }
        }
        photoCount = pCount
        videoCount = vCount
        mediaCountSubtitle = Self.formatMediaSubtitle(photos: pCount, videos: vCount)
        lastPrefetchRange = 0..<0
        rebuildSearchHighlights(query: trimmedQuery, assets: visible)
        if let lbId = lightboxAssetId, indexMap[lbId] == nil { lightboxAssetId = nil }

        selectionState.prune(validIds: Set(indexMap.keys))
        if showInspector {
            triggerSelectedAssetDetailRefresh()
        }
    }
}
