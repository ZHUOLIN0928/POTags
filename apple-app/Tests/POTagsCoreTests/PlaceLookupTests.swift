import Foundation
import Testing
@testable import POTagsCore

struct PlaceLookupTests {
    @Test("Dense geocoding keeps all IDs and caps only uncached grid cells")
    func grouping() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cached = GeoCoordinate(latitude: 25, longitude: 120)
        try JSONEncoder().encode([cached.gridKey: "已缓存"]).write(
            to: root.appendingPathComponent("geo-place-cache-v1.json")
        )
        let cache = AppleGeoPlacemarkCache()
        await cache.configure(directoryPath: root.path)
        let same = GeoCoordinate(latitude: 28.1, longitude: 122.3)
        let lookup = await cache.prepareLookup(for: Array(0..<50_000)) { index in
            if index == 0 { return ("first", cached) }
            if index < 100 { return ("one-\(index)", GeoCoordinate(latitude: 30, longitude: Double(index))) }
            return ("many-\(index)", same)
        }
        let result = try #require(lookup)
        #expect(result.cached == ["first": "已缓存"])
        #expect(result.pending.count == 80)
        let dense = try #require(result.pending.first)
        #expect(dense.coordinate == same)
        #expect(dense.ids.count == 49_900)
        #expect(dense.ids.first == "many-100")
        #expect(dense.ids.last == "many-49999")
    }

    @Test("Switched and cancelled geocoders cannot overwrite the active library")
    func switchedLibrary() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([0xff, 0xd8, 0xff, 0xfe, 0x00, 0x03, 0x41, 0xff, 0xd9]).write(to: dir.appendingPathComponent("photo.jpg"))
        let backend = LocalInteractiveBackend()
        let old = await backend.loadLocalDirectories(libraryName: "A", dbDir: dir.path, rootPaths: [])
        let current = await backend.loadLocalDirectories(libraryName: "B", dbDir: dir.path, rootPaths: [dir.path])
        let list = try await backend.assetsList(AssetsListParams(libraryId: current.libraryId, limit: 5))
        let asset = try #require(list.items.first)
        let id = asset.assetId
        await backend.updateAssetLocationLabels([id: "22.25°N, 113.5°E"], forLibrary: current.libraryId)
        await backend.updateAssetLocationLabels([id: "珠海"], forLibrary: current.libraryId)
        await backend.updateAssetLocationLabels([id: "旧库"], forLibrary: old.libraryId)
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await backend.updateAssetLocationLabels([id: "已取消"], forLibrary: current.libraryId)
        }.value
        let detail = try await backend.assetsDetail(AssetsDetailParams(assetId: id))
        #expect(detail.asset.locationLabel == "珠海")
        #expect(detail.asset.gpsLatitude == 22.25)
        #expect(detail.asset.gpsLongitude == 113.5)
    }
}
