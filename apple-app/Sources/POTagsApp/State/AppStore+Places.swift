import Foundation
import SwiftUI
import POTagsCore

/// 隔离的地理分布索引子状态（O(1) 读取，零侧边栏/网格每帧 O(N) 扫描开销）
@MainActor
@Observable
public final class PlacesIndexState {
    public struct PlaceSummary: Identifiable, Equatable, Sendable {
        public let placeName: String
        public let count: Int
        public let center: GeoCoordinate
        public var id: String { placeName }
    }

    public struct GeotaggedItem: Identifiable, Sendable {
        public let asset: AssetSummary
        public let coord: GeoCoordinate
        public let filePath: String?
        public var id: String { asset.assetId }
    }

    @ObservationIgnored fileprivate var geocodingTask: Task<Void, Never>?
    public private(set) var revision: UInt64 = 0
    public var geotaggedItems: [GeotaggedItem] = [] {
        didSet { revision &+= 1 }
    }
    public var topPlaces: [PlaceSummary] = []

    public init() {}

    func resetForLibrarySwitch() {
        geocodingTask?.cancel()
        geocodingTask = nil
        geotaggedItems = []
        topPlaces = []
    }

    public func rebuild(from source: [AssetSummary], pathMap: [String: String]) {
        struct Bucket {
            var count: Int = 0
            var sumLat: Double = 0
            var sumLon: Double = 0
        }
        var items: [GeotaggedItem] = []
        items.reserveCapacity(min(source.count, 512))
        var buckets: [String: Bucket] = [:]

        for asset in source {
            guard let coord = LocationGeoService.coordinate(for: asset) else { continue }
            items.append(GeotaggedItem(asset: asset, coord: coord, filePath: pathMap[asset.assetId]))
            let rawLabel = asset.locationLabel ?? LocationGeoService.offlinePlaceName(
                latitude: coord.latitude,
                longitude: coord.longitude
            )
            let name = rawLabel.map { LocationGeoService.shortPlaceName(from: $0) } ?? "解析中"
            var b = buckets[name] ?? Bucket()
            b.count += 1
            b.sumLat += coord.latitude
            b.sumLon += coord.longitude
            buckets[name] = b
        }

        let sortedPlaces = buckets
            .map { name, b in
                PlaceSummary(
                    placeName: name,
                    count: b.count,
                    center: GeoCoordinate(latitude: b.sumLat / Double(b.count), longitude: b.sumLon / Double(b.count))
                )
            }
            .sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs.placeName < rhs.placeName
            }

        self.geotaggedItems = items
        if self.topPlaces != sortedPlaces {
            self.topPlaces = sortedPlaces
        }
    }
}

@MainActor
private enum ProgressiveRPCRegistry {
    private final class Entry {
        weak var store: AppStore?
        let id: UUID
        let task: Task<Void, Never>

        init(store: AppStore, id: UUID, task: Task<Void, Never>) {
            self.store = store
            self.id = id
            self.task = task
        }
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]

    static func cancel(for store: AppStore) {
        let key = ObjectIdentifier(store)
        if let existing = entries.removeValue(forKey: key), existing.store === store {
            existing.task.cancel()
        }
    }

    static func set(_ task: Task<Void, Never>, id: UUID, for store: AppStore) {
        entries = entries.filter { $0.value.store != nil }
        let key = ObjectIdentifier(store)
        if let existing = entries.removeValue(forKey: key), existing.store === store {
            existing.task.cancel()
        }
        entries[key] = Entry(store: store, id: id, task: task)
    }

    static func clear(id: UUID, for store: AppStore) {
        let key = ObjectIdentifier(store)
        if let existing = entries[key], existing.id == id {
            entries.removeValue(forKey: key)
        }
    }
}

/// 全量分页资产拉取、GPS 地点统计与 Apple 官方 `CoreLocation` (`CLGeocoder`) 后台地名精修
@MainActor
public extension AppStore {
    internal func cancelProgressiveRPCHydration() {
        ProgressiveRPCRegistry.cancel(for: self)
    }

    /// `.unixSocketRPC` 首屏极速分页加载：先以 `limit: 400` 立即上屏（<50ms），再脱离主线程收集后续页并仅做一次干净提交
    internal func fetchAssetsProgressiveRPC(
        libraryId: String,
        albumId: String?,
        requestToken: UInt64,
        source: SourceIdentity,
        isCurrent: @escaping @MainActor () -> Bool
    ) async throws {
        cancelProgressiveRPCHydration()
        let client = rpcBackend
        let firstPage = try await client.assetsList(
            AssetsListParams(libraryId: libraryId, albumId: albumId, cursor: nil, limit: 400)
        )
        guard isCurrent() else { return }

        recordPrimaryAbsPaths(from: firstPage.items)
        let firstFiltered = applyGridFiltersAndScope(firstPage.items, allowedAlbumIds: nil, trimmedQuery: "")
        await commitProjectedAssets(
            firstFiltered,
            trimmedQuery: "",
            isCurrent: isCurrent,
            bumpGridNonce: true,
            reportedTotalCount: firstPage.totalCount
        )

        guard let initialCursor = firstPage.nextCursor, !initialCursor.isEmpty, !firstPage.items.isEmpty else {
            return
        }

        let baseItems = firstPage.items
        let initialTotal = firstPage.totalCount
        let hydrationId = UUID()
        let backgroundTask = Task.detached(priority: .utility) { [weak self] in
            var collected = baseItems
            if initialTotal > collected.count {
                collected.reserveCapacity(min(initialTotal, 20_000))
            }
            var cursor: String? = initialCursor
            var pages = 0
            var latestTotal = initialTotal
            let maxBackgroundPages = 200

            while let nextCursor = cursor, !nextCursor.isEmpty, pages < maxBackgroundPages {
                do {
                    try await Task.sleep(for: .milliseconds(25))
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                guard let page = try? await client.assetsList(
                    AssetsListParams(libraryId: libraryId, albumId: albumId, cursor: nextCursor, limit: 1000)
                ) else { break }
                guard !Task.isCancelled else { break }
                if page.items.isEmpty { break }
                collected.append(contentsOf: page.items)
                latestTotal = max(latestTotal, page.totalCount)
                pages += 1
                cursor = page.nextCursor
            }

            let finishedItems: [AssetSummary]? = (!Task.isCancelled && pages > 0) ? collected : nil
            let finalTotal = latestTotal
            let filteredToCommit: [AssetSummary]? = await MainActor.run {
                guard let store = self else { return nil }
                ProgressiveRPCRegistry.clear(id: hydrationId, for: store)
                guard let finalItems = finishedItems,
                      !Task.isCancelled,
                      isCurrent() else {
                    return nil
                }
                return store.applyGridFiltersAndScope(finalItems, allowedAlbumIds: nil, trimmedQuery: "")
            }

            guard let filteredToCommit, let store = self else { return }
            await store.commitProjectedAssets(
                filteredToCommit,
                trimmedQuery: "",
                isCurrent: isCurrent,
                bumpGridNonce: false,
                reportedTotalCount: finalTotal
            )
        }
        ProgressiveRPCRegistry.set(backgroundTask, id: hydrationId, for: self)
    }

    /// 无上限分页拉取资产列表（彻底解除 5,000 项显示上限，兼容 16k–100k+ 外置盘大图库）
    func fetchAllAssets(libraryId: String, albumId: String?) async throws -> [AssetSummary] {
        let client = activeClient
        let pageSize = dataSourceMode == .unixSocketRPC ? 1000 : 10_000
        var collected: [AssetSummary] = []
        var cursor: String? = nil
        var pages = 0
        while pages < 200 {
            try Task.checkCancellation()
            let page = try await client.assetsList(
                AssetsListParams(libraryId: libraryId, albumId: albumId, cursor: cursor, limit: pageSize)
            )
            try Task.checkCancellation()
            if collected.isEmpty && page.totalCount > 0 {
                collected.reserveCapacity(page.totalCount)
            }
            collected.append(contentsOf: page.items)
            pages += 1
            guard let next = page.nextCursor, !next.isEmpty, !page.items.isEmpty else {
                break
            }
            cursor = next
        }
        return collected
    }

    /// 轻量级拉取带 GPS 坐标的地点资产列表（走后端 `places.points` RPC，无需把 20 万条全量 AssetSummary 拉进内存）
    @discardableResult
    func loadPlacesPointsRPC(libraryId: String) async -> Bool {
        guard dataSourceMode == .unixSocketRPC, rpcConnected else { return false }
        let source = currentSource
        do {
            let res = try await rpcBackend.placesPoints(PlacesPointsParams(libraryId: libraryId, limit: 50_000))
            guard !Task.isCancelled, currentSource == source else { return false }
            let previewDir = activeLibraryDbDir
            let stubs: [AssetSummary] = res.items.map { item in
                AssetSummary(
                    assetId: item.assetId,
                    originLibraryId: libraryId,
                    mediaKind: item.mediaKind,
                    primaryFilename: item.primaryFilename,
                    capturedAt: item.capturedAt,
                    importedAt: item.importedAt,
                    width: nil,
                    height: nil,
                    durationMs: nil,
                    locationLabel: item.locationLabel,
                    gpsLatitude: item.gpsLatitude,
                    gpsLongitude: item.gpsLongitude,
                    cameraMake: nil,
                    cameraModel: nil,
                    thumbRelPath: item.thumbRelPath,
                    isFavorite: false,
                    rating: 0,
                    isOnline: item.isOnline,
                    hashState: .verified,
                    aiProvenanceKind: .unknown
                )
            }
            var paths = allFilePathMap
            if !previewDir.isEmpty {
                let dbURL = URL(fileURLWithPath: previewDir, isDirectory: true)
                for item in res.items where paths[item.assetId] == nil {
                    if let rel = item.thumbRelPath, !rel.isEmpty {
                        paths[item.assetId] = dbURL.appendingPathComponent(rel).path
                    }
                }
            }
            placesState.rebuild(from: stubs, pathMap: paths)
            return true
        } catch {
            return false
        }
    }

    func rebuildPlacesIndex() {
        let source = cachedAllAssets.isEmpty ? assets : cachedAllAssets
        let paths = allFilePathMap.isEmpty ? localFilePathMap : allFilePathMap
        placesState.rebuild(from: source, pathMap: paths)
    }

    /// 使用 Apple 官方 `CoreLocation` (`CLGeocoder`) 按 ~1km 网格后台精修精确地名（市/区/地标），
    /// 并持久缓存到外置盘 `<dbDir>/geo-place-cache-v1.json`，精修结果即时回写自然语言搜索语料。
    func startBackgroundAppleGeocoding() {
        placesState.geocodingTask?.cancel()
        placesState.geocodingTask = nil
        rebuildPlacesIndex()
        guard !placesState.geotaggedItems.isEmpty else { return }
        let dbDir = activeLibraryDbDir
        let libraryID = activeLibraryId
        let geoCache = AppleGeoPlacemarkCache()

        placesState.geocodingTask = Task(priority: .utility) { [weak self] in
            guard !Task.isCancelled else { return }
            await geoCache.configure(directoryPath: dbDir)
            guard !Task.isCancelled, let plan = await geoCache.prepareLookup(
                for: self?.placesState.geotaggedItems ?? [],
                extract: { ($0.id, $0.coord) }
            ) else { return }

            if !plan.cached.isEmpty {
                await self?.applyGeocodedLocationUpdates(plan.cached, libraryID: libraryID, dbDir: dbDir)
            }

            var batch: [String: String] = [:]
            var fetchedCount = 0
            for cell in plan.pending {
                guard !Task.isCancelled, self?.activeLibraryId == libraryID,
                      self?.activeLibraryDbDir == dbDir else { return }
                if let resolved = await geoCache.reverseGeocode(cell.coordinate) {
                    guard !Task.isCancelled else { return }
                    for id in cell.ids { batch[id] = resolved }
                    fetchedCount += 1
                    // Show the first result promptly, then coalesce index rebuilds.
                    if fetchedCount == 1 || fetchedCount % 5 == 0 {
                        await self?.applyGeocodedLocationUpdates(batch, libraryID: libraryID, dbDir: dbDir)
                        batch.removeAll(keepingCapacity: true)
                        guard !Task.isCancelled else { return }
                        await geoCache.flush()
                    }
                }
                do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            }
            if !batch.isEmpty {
                await self?.applyGeocodedLocationUpdates(batch, libraryID: libraryID, dbDir: dbDir)
            }
            guard !Task.isCancelled else { return }
            await geoCache.flush()
        }
    }

    private func applyGeocodedLocationUpdates(_ updates: [String: String], libraryID: String, dbDir: String) async {
        guard !Task.isCancelled, activeLibraryId == libraryID,
              activeLibraryDbDir == dbDir else { return }
        if dataSourceMode == .localFolder {
            await localBackend.updateAssetLocationLabels(updates, forLibrary: libraryID)
        }
        // MainActor may have switched libraries while the backend was busy.
        guard !Task.isCancelled, activeLibraryId == libraryID,
              activeLibraryDbDir == dbDir else { return }
        for (aid, label) in updates {
            if let i = cachedAllAssetIndexById[aid], cachedAllAssets.indices.contains(i), cachedAllAssets[i].assetId == aid {
                cachedAllAssets[i].setResolvedPlace(label)
            }
            if let i = assetIndexById[aid], assets.indices.contains(i), assets[i].assetId == aid {
                assets[i].setResolvedPlace(label)
            }
        }
        rebuildPlacesIndex()
    }

    /// 新增/恢复原图目录后立即挂载历史外置盘缓存并续跑 OCR / 画质 / 人脸 / 地点精修任务
    func resumeBackgroundWorkersAfterMount() async {
        guard dataSourceMode == .localFolder, !cachedAllAssets.isEmpty else { return }
        await analysisCache.configure(directoryPath: activeLibraryDbDir)
        ensureJobTickerRunning()
        Task { await restorePersistedUserTags() }
        startBackgroundAppleGeocoding()
        startBackgroundThumbnailPrewarm()
        if preferences.enableFaceRecognition { startBackgroundFaceDetection() }
        if preferences.enableQualityAndDedup { startBackgroundQualityAndDedup() }
        if preferences.enableIdleAnalysis && preferences.enableAutoOCR { startBackgroundAutoOCR() }
    }

    /// 从地图地点视图一键跳转至照片墙并按该地点自然语言搜索过滤
    func openLocationInPhotoGrid(_ placeKeyword: String) {
        selectDestination(.allPhotos)
        searchText = placeKeyword
        scheduleSearchRefresh()
    }
}
