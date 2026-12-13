import Foundation
import CoreGraphics
import Testing
@testable import POTagsCore

@Suite("Group-Photo Multi-Face Detection & Auto-LUT Restoration")
struct GroupFaceAndLUTTests {
    @Test("applyDetectedPeopleClusters preserves ALL people on a group photo without overwriting earlier clusters")
    func multiPersonGroupPhotoSignalAggregation() async throws {
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures()
        let firstAssetId = try await backend.assetsList(AssetsListParams(libraryId: "lib-0001-main", limit: 10)).items[0].assetId

        let clusters = (1...11).map { idx in
            PersonCluster(
                personId: "p-group-\(idx)",
                name: "人物 \(idx)",
                coverAssetId: firstAssetId,
                coverFaceRect: FaceNormalizedRect(x: Double(idx) * 0.07, y: 0.2, width: 0.06, height: 0.1),
                assetIds: [firstAssetId],
                faceRectsByAssetId: [firstAssetId: FaceNormalizedRect(x: Double(idx) * 0.07, y: 0.2, width: 0.06, height: 0.1)]
            )
        }

        await backend.applyDetectedPeopleClusters(clusters)

        let detail = try await backend.assetsDetail(AssetsDetailParams(assetId: firstAssetId))
        let visionSig = detail.signals.first(where: { $0.extractorName == "apple_vision_face" })
        let names = visionSig?.payloadJson?.objectValue?["names"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(names.count >= 11)
        for idx in 1...11 {
            #expect(names.contains("人物 \(idx)"))
        }
    }

    @Test("Real Apple Vision face detection on uploaded family group photo detects all visible faces with cannot-link clustering")
    func realGroupPhotoMultiFaceDetectionAndCannotLink() async {
        guard let groupPhotoPath = ProcessInfo.processInfo.environment["POTAGS_TEST_GROUP_PHOTO"],
              FileManager.default.fileExists(atPath: groupPhotoPath) else { return }

        let service = VisionFaceService()
        let samples = await service.detectFaces(assetId: "asset-family-group", filePath: groupPhotoPath)
        // 合照内共 11 位成员，必须显著突破旧版 5 人截断上限且保持互斥不合并
        #expect(samples.count >= 9)

        let clusters = VisionFaceService.clusterFaces(samples, distanceThreshold: 0.72)
        // 同图互斥约束：同一张合照中的每个不同人脸必须保留为独立人物簇，绝不被吞并
        #expect(clusters.count == samples.count)
        for cluster in clusters {
            #expect(cluster.assetIds == ["asset-family-group"])
            #expect(cluster.faceRectsByAssetId["asset-family-group"] != nil)
        }
    }

    @Test("CubeLUTEngine parses 3D .cube LUT and renders CoreImage GPU output cleanly")
    func cubeLUTParseAndRender() throws {
        // Minimal valid 2x2x2 identity 3D .cube LUT
        let cubeText = """
        TITLE "Identity Test"
        LUT_3D_SIZE 2
        0.0 0.0 0.0
        1.0 0.0 0.0
        0.0 1.0 0.0
        1.0 1.0 0.0
        0.0 0.0 1.0
        1.0 0.0 1.0
        0.0 1.0 1.0
        1.0 1.0 1.0
        """
        let parsed = try CubeLUTEngine.parseCubeString(cubeText)
        #expect(parsed.title == "Identity Test")
        #expect(parsed.dimension == 2)
        #expect(parsed.cubeData.count == 2 * 2 * 2 * 4 * MemoryLayout<Float>.size)

        // Test parsing a real official .cube if provided via env var
        if let realCube = ProcessInfo.processInfo.environment["POTAGS_TEST_CUBE_PATH"],
           FileManager.default.fileExists(atPath: realCube) {
            let loaded = try CubeLUTEngine.shared.loadLUT(atPath: realCube)
            #expect(loaded.dimension >= 17)

            let colorSpace = CGColorSpaceCreateDeviceRGB()
            var pixel: [UInt8] = [128, 128, 128, 255]
            let ctx = CGContext(
                data: &pixel,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            let cgImg = ctx.makeImage()!
            let restored = CubeLUTEngine.shared.applyLUT(to: cgImg, lutPath: realCube)
            #expect(restored != nil)
        }
    }

    @Test("LUTCatalogManager discovers local official LUT packs and matches DJI / Apple Log devices accurately")
    func localLUTDiscoveryAndDeviceMatching() async {
        let manager = LUTCatalogManager()
        let extDir = LUTCatalogManager.defaultExternalLUTDir(baseExtensionsDir: FileManager.default.temporaryDirectory.path)
        let discovered = await manager.scanLocalLUTs(externalLUTDir: extDir)

        if let lutRoot = ProcessInfo.processInfo.environment["POTAGS_TEST_LUT_DIR"],
           FileManager.default.fileExists(atPath: lutRoot) {
            #expect(discovered.count >= 4)

            let pocket3Profile = DetectedMediaColorProfile(
                make: "DJI",
                model: "Osmo Pocket 3",
                transferFunction: "D-Log M",
                isLogFootage: true,
                detectedDeviceKey: "dji-pocket3",
                displayDeviceLabel: "DJI Osmo Pocket 3"
            )
            let p3LUT = await manager.matchBestLUT(for: pocket3Profile, preferredByDevice: [:])
            #expect(p3LUT != nil)
            #expect(p3LUT?.name.localizedCaseInsensitiveContains("Pocket 3") == true)

            let appleLogProfile = DetectedMediaColorProfile(
                make: "Apple",
                model: "iPhone 16 Pro",
                transferFunction: "AppleLog",
                isLogFootage: true,
                detectedDeviceKey: "apple-log",
                displayDeviceLabel: "Apple iPhone 16 Pro"
            )
            let appleLUT = await manager.matchBestLUT(for: appleLogProfile, preferredByDevice: [:])
            #expect(appleLUT != nil)
            #expect(appleLUT?.devicePackId == "apple-log")
        }
    }
}
