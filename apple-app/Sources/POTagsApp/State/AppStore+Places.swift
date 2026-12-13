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

    public var geotaggedItems: [GeotaggedItem] = []
    public var topPlaces: [PlaceSummary] = []

    public init() {}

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
            let name = rawLabel.map { LocationGeoService.shortPlaceName(from: $0) } ?? "未解析区域"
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

/// 全量分页资产拉取、GPS 地点统计与 Apple 官方 `CoreLocation` (`CLGeocoder`) 后台地名精修
@MainActor
public extension AppStore {
    /// 无上限分页拉取资产列表（彻底解除 5,000 项显示上限，兼容 16k–100k+ 外置盘大图库）
    func fetchAllAssets(libraryId: String, albumId: String?) async throws -> [AssetSummary] {
        let pageSize = dataSourceMode == .unixSocketRPC ? 1000 : 10_000
        var collected: [AssetSummary] = []
        var cursor: String? = nil
        var pages = 0
        while pages < 200 {
            let page = try await activeClient.assetsList(
                AssetsListParams(libraryId: libraryId, albumId: albumId, cursor: cursor, limit: pageSize)
            )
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

    func rebuildPlacesIndex() {
        let source = cachedAllAssets.isEmpty ? assets : cachedAllAssets
        let paths = allFilePathMap.isEmpty ? localFilePathMap : allFilePathMap
        placesState.rebuild(from: source, pathMap: paths)
    }

    /// 使用 Apple 官方 `CoreLocation` (`CLGeocoder`) 按 ~1km 网格后台精修精确地名（市/区/地标），
    /// 并持久缓存到外置盘 `<dbDir>/geo-place-cache-v1.json`，精修结果即时回写自然语言搜索语料。
    func startBackgroundAppleGeocoding() {
        rebuildPlacesIndex()
        let geotagged = placesState.geotaggedItems
        guard !geotagged.isEmpty else { return }
        let dbDir = activeLibraryDbDir
        let geoCache = AppleGeoPlacemarkCache()

        var assetIdsByGrid: [String: (coord: GeoCoordinate, assetIds: [String])] = [:]
        for entry in geotagged {
            let key = entry.coord.gridKey
            if var existing = assetIdsByGrid[key] {
                existing.assetIds.append(entry.asset.assetId)
                assetIdsByGrid[key] = existing
            } else {
                assetIdsByGrid[key] = (entry.coord, [entry.asset.assetId])
            }
        }
        let sortedGrids = assetIdsByGrid.values.sorted { $0.assetIds.count > $1.assetIds.count }

        Task(priority: .utility) { [weak self] in
            await geoCache.configure(directoryPath: dbDir)

            var cachedUpdates: [String: String] = [:]
            var pendingGrids: [(coord: GeoCoordinate, assetIds: [String])] = []
            for grid in sortedGrids {
                if let cached = await geoCache.cachedPlace(for: grid.coord) {
                    for aid in grid.assetIds { cachedUpdates[aid] = cached }
                } else {
                    pendingGrids.append(grid)
                }
            }
            if !cachedUpdates.isEmpty, let self {
                await self.applyGeocodedLocationUpdates(cachedUpdates)
            }

            var fetchedCount = 0
            for grid in pendingGrids.prefix(80) {
                guard let self, !Task.isCancelled else { break }
                if let resolved = await geoCache.reverseGeocode(grid.coord) {
                    var batch: [String: String] = [:]
                    for aid in grid.assetIds { batch[aid] = resolved }
                    await self.applyGeocodedLocationUpdates(batch)
                    fetchedCount += 1
                    if fetchedCount % 5 == 0 {
                        await geoCache.flush()
                    }
                }
                try? await Task.sleep(for: .milliseconds(1300))
            }
            await geoCache.flush()
        }
    }

    private func applyGeocodedLocationUpdates(_ updates: [String: String]) async {
        guard !updates.isEmpty else { return }
        if dataSourceMode != .unixSocketRPC {
            await localBackend.updateAssetLocationLabels(updates)
        }
        for (aid, label) in updates {
            if let cIdx = cachedAllAssetIndexById[aid], cIdx < cachedAllAssets.count {
                cachedAllAssets[cIdx].locationLabel = label
            }
            if let idx = assetIndexById[aid], idx < assets.count {
                assets[idx].locationLabel = label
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
