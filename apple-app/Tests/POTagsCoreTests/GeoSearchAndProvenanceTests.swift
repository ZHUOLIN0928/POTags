import Foundation
import Testing
@testable import POTagsCore

@Suite("GPS Reverse Geocoding, Multi-Keyword Search, Real Metrics & Adobe Provenance Guard")
struct GeoSearchAndProvenanceTests {
    @Test("Offline reverse geocoding resolves Macau/Zhuhai/Tokyo and parses ISO 6709 & legacy coordinates")
    func offlineGeoAndParsers() {
        #expect(LocationGeoService.offlinePlaceName(latitude: 22.1987, longitude: 113.5439) == "中国 澳门特别行政区")
        #expect(LocationGeoService.offlinePlaceName(latitude: 22.2710, longitude: 113.5767) == "中国 广东省 珠海市")
        #expect(LocationGeoService.offlinePlaceName(latitude: 35.6762, longitude: 139.6503) == "日本 东京都")
        #expect(LocationGeoService.shortPlaceName(from: "中国 澳门特别行政区") == "澳门")

        let iso = LocationGeoService.parseISO6709("+22.1987+113.5439+012.3/")
        #expect(iso != nil)
        #expect(abs((iso?.latitude ?? 0) - 22.1987) < 0.001)
        #expect(abs((iso?.longitude ?? 0) - 113.5439) < 0.001)

        let legacy = LocationGeoService.parseLegacyCoordinateLabel("22.199°N, 113.544°E")
        #expect(legacy != nil)
        #expect(abs((legacy?.latitude ?? 0) - 22.199) < 0.001)
    }

    @Test("Natural-language location and multi-keyword search terms extract cleanly")
    func multiKeywordAndNaturalLanguageTerms() {
        #expect(LocationGeoService.extractSearchTerms(from: "条纹 蓝色") == ["条纹", "蓝色"])
        #expect(LocationGeoService.extractSearchTerms(from: "条纹、蓝色，海边") == ["条纹", "蓝色", "海边"])
        #expect(LocationGeoService.extractSearchTerms(from: "在澳门拍的照片") == ["澳门"])
        #expect(LocationGeoService.extractSearchTerms(from: "澳门夜景") == ["澳门", "夜景"])
    }

    @Test("Adobe Photoshop/Lightroom XMP with aux:ImageNumber is NEVER misclassified as AI generated")
    func adobeXMPNotMisclassifiedAsAI() {
        let adobeXMP = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
          <rdf:RDF xmlns:aux="http://ns.adobe.com/exif/1.0/aux/">
            <rdf:Description xmp:CreatorTool="Adobe Photoshop CS6 (Windows)" aux:ImageNumber="14829"/>
          </rdf:RDF>
        </x:xmpmeta>
        """
        var fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE1])
        let xmpBytes = Data(adobeXMP.utf8)
        let segLen = UInt16(xmpBytes.count + 2)
        fakeJPEG.append(UInt8(segLen >> 8))
        fakeJPEG.append(UInt8(segLen & 0xFF))
        fakeJPEG.append(xmpBytes)
        fakeJPEG.append(contentsOf: [0xFF, 0xDA])
        // Even if compressed JPEG payload after SOS randomly contains "midjourney", metadataOnlySlice must ignore it
        fakeJPEG.append(contentsOf: "midjourney_random_entropy".utf8)

        let (kind, _) = AIProvenanceProbe.detect(
            filename: "IMG_2012_0918.JPG",
            ext: "jpg",
            make: "Canon",
            model: "Canon EOS 5D Mark II",
            software: "Adobe Photoshop CS6 (Windows)",
            headerSlice: fakeJPEG
        )
        #expect(kind == .cameraOriginal)

        let (fireflyKind, _) = AIProvenanceProbe.detect(
            filename: "IMG_2025.JPG",
            ext: "jpg",
            make: "Apple",
            model: "iPhone 17 Pro",
            software: "Adobe Firefly Generative Fill",
            headerSlice: Data()
        )
        #expect(fireflyKind == .aiAssisted)

        let (mjKind, _) = AIProvenanceProbe.detect(
            filename: "poster_midjourney_v6.png",
            ext: "png",
            make: nil,
            model: nil,
            software: nil,
            headerSlice: Data()
        )
        #expect(mjKind == .aiGenerated)
    }

    @Test("LocalInteractiveBackend supports multi-keyword AND search across location, tags, and real system metrics")
    func backendMultiKeywordAndRealMetrics() async throws {
        let snap = SystemResourceMetrics.sample()
        #expect(snap.processFootprintMB > 0)

        let backend = LocalInteractiveBackend()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("potags-geo-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let p1 = dir.appendingPathComponent("striped_blue_shirt.jpg")
        let p2 = dir.appendingPathComponent("striped_red_shirt.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xFE, 0x00, 0x03, 0x41, 0xFF, 0xD9]).write(to: p1)
        try Data([0xFF, 0xD8, 0xFF, 0xFE, 0x00, 0x03, 0x42, 0xFF, 0xD9]).write(to: p2)

        let created = await backend.loadLocalDirectories(libraryName: "GeoTest", dbDir: dir.path, rootPaths: [dir.path])
        let all = try await backend.assetsList(AssetsListParams(libraryId: created.libraryId, limit: 100))
        #expect(all.items.count == 2)

        let id1 = all.items.first(where: { $0.primaryFilename == "striped_blue_shirt.jpg" })!.assetId
        let id2 = all.items.first(where: { $0.primaryFilename == "striped_red_shirt.jpg" })!.assetId
        await backend.updateAssetLocationLabels([
            id1: "中国 澳门特别行政区 路氹城",
            id2: "中国 广东省 珠海市 香洲区"
        ])
        _ = try await backend.assetsUpsertSignal(AssetsUpsertSignalParams(
            assetId: id1, signalType: "user_tags", extractorName: "user_tags", extractorVersion: "1",
            confidence: 1.0, textSummary: "条纹 蓝色 衬衫", payloadJson: .object(["tags": .array([.string("条纹"), .string("蓝色")])])
        ))
        _ = try await backend.assetsUpsertSignal(AssetsUpsertSignalParams(
            assetId: id2, signalType: "user_tags", extractorName: "user_tags", extractorVersion: "1",
            confidence: 1.0, textSummary: "条纹 红色 衬衫", payloadJson: .object(["tags": .array([.string("条纹"), .string("红色")])])
        ))

        let both = try await backend.searchQuery(SearchQueryParams(libraryId: created.libraryId, query: "条纹 蓝色", limit: 20))
        #expect(both.items.map(\.assetId) == [id1])

        let macauNL = try await backend.searchQuery(SearchQueryParams(libraryId: created.libraryId, query: "在澳门拍的照片", limit: 20))
        #expect(macauNL.items.map(\.assetId) == [id1])

        let macauBlue = try await backend.searchQuery(SearchQueryParams(libraryId: created.libraryId, query: "澳门 蓝色", limit: 20))
        #expect(macauBlue.items.map(\.assetId) == [id1])

        let status = try await backend.jobsStatus(JobsStatusParams(libraryId: created.libraryId))
        #expect((status.resourceBudget?.memoryFootprintMb ?? 0) > 0)
        #expect(status.resourceBudget?.availableMemoryPct != nil)
    }
}
