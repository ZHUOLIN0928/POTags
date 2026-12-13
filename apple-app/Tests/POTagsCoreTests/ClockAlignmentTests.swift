import Foundation
import Testing
@testable import POTagsCore

private struct ClockTransport: RPCFrameTransport {
    let fixture: Data

    func sendAndReceive(_ frame: Data) async throws -> Data {
        let root = try #require(JSONSerialization.jsonObject(with: fixture) as? [String: Any])
        let wire = try #require(JSONSerialization.jsonObject(with: frame) as? [String: Any])
        let params = try #require(wire["params"] as? [String: Any])
        let key: String
        switch wire["method"] as? String {
        case "clock.preview":
            #expect(params["library_id"] as? String == "shoot")
            #expect(params["utc_offset_minutes"] as? Int == 480)
            let anchor = try #require(params["target"] as? [String: Any])
            #expect(anchor["path"] as? String == "/demo/shot.tiff")
            #expect(anchor["byte_size"] as? Int == 128)
            #expect(anchor["asset_id"] == nil)
            key = "preview"
        case "clock.apply":
            #expect(params["preview_token"] as? String == "sample-only")
            #expect(params["asset_ids"] as? [String] == ["camera-b"])
            #expect(params["confirm_device"] as? Bool == true)
            #expect(params["confirm_timezone"] as? Bool == false)
            key = "mutation"
        case "clock.history":
            #expect(params["include_projection"] as? Bool == true)
            key = "history"
        case "clock.undo":
            #expect(params["batch_id"] as? String == "example")
            key = "mutation"
        default:
            throw POTagsBackendError.invalidState("Unexpected clock request")
        }
        let result = try #require(root[key])
        return try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": wire["id"] as? String ?? "clock", "result": result
        ])
    }
}

private extension LocalInteractiveBackend {
    /// The in-memory local mirror has no dependency on the user's file system.
    func seedClockPhotos() {
        let library = currentLibraryMetadata().id
        for (id, date) in [("a", "2026-07-01T00:01:00Z"), ("b", "2026-06-30T23:56:00Z")] {
            let file = FileInstance(fileId: id, relPath: "shot.tiff", role: .primary,
                                    mimeType: "image/tiff", byteSize: 128, hashState: .verified)
            assetsById[id] = AssetSummary(
                assetId: id, originLibraryId: library, mediaKind: .photo, primaryFilename: file.relPath,
                capturedAt: date, importedAt: date, width: 1, height: 1, durationMs: nil,
                locationLabel: nil, cameraMake: "Example", cameraModel: "Camera",
                thumbRelPath: nil, isFavorite: false, rating: 0, isOnline: true,
                hashState: .verified, aiProvenanceKind: .cameraOriginal, files: [file]
            )
            assetOrder.append(id)
            assetFileURLById[id] = id == "b" ? "/demo/shot.tiff" : "/different/shot.tiff"
        }
    }
}

@Suite("Camera alignment · native projection and RPC")
struct ClockAlignmentTests {
    private func client() throws -> UnixSocketRPCBackend {
        let path = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("contracts/fixtures/sample_clock.json")
        return UnixSocketRPCBackend(transport: ClockTransport(fixture: try Data(contentsOf: path)))
    }

    @Test("Wire fields and native RPC methods agree with the extension fixture")
    func roundTrip() async throws {
        let rpc = try client()
        let request = ClockRequest(libraryID: "shoot", reference: .catalog("camera-a"),
                                   target: .local(path: "/demo/shot.tiff", byteSize: 128),
                                   beforeMinutes: 60, afterMinutes: 60, utcOffsetMinutes: 480)
        let plan = try await rpc.clockPreview(request)
        #expect(plan.offsetMS == 420_000)
        #expect(plan.confirmDevice && !plan.confirmZone)
        let receipt = try await rpc.clockApply(request, token: plan.token, selectedIDs: [plan.targetID],
                                               confirmDevice: true, confirmZone: false)
        let history = try await rpc.clockHistory(libraryID: "shoot", includeProjection: true)
        #expect(history.batches.first?.id == receipt.batchID)
        #expect(history.changes.first?.capturedAt == plan.referenceAt)
        let undo = try await rpc.clockUndo(libraryID: "shoot", batchID: receipt.batchID)
        #expect(undo.count == receipt.count)
    }

    @Test("Projection updates the right file, reorders the wall and undoes without a second shift")
    func projection() async throws {
        let backend = LocalInteractiveBackend()
        _ = await backend.loadLocalDirectories(libraryName: "Demo", dbDir: "/synthetic", rootPaths: [])
        await backend.seedClockPhotos()
        let meta = await backend.currentLibraryMetadata()
        let rpc = try client()
        let changes = try await rpc.clockHistory(libraryID: "shoot", includeProjection: true).changes
        let stale = await backend.mirrorClockChanges(changes, localID: meta.id, dbDir: "/other")
        #expect(!stale)
        let shifted = await backend.mirrorClockChanges(changes, localID: meta.id, dbDir: meta.dbDir)
        let replay = await backend.mirrorClockChanges(changes, localID: meta.id, dbDir: meta.dbDir)
        #expect(shifted && !replay)
        let filters = SearchFilters(dateFrom: "2026-07-01", dateTo: "2026-07-01")
        let query = SearchQueryParams(libraryId: meta.id, query: "", filters: filters)
        let current = try await backend.searchQuery(query)
        #expect(current.items.map(\.id) == ["b", "a"])
        #expect(current.items.first?.capturedAt == changes.first?.capturedAt)
        #expect(current.items.last?.capturedAt == "2026-07-01T00:01:00Z")
        let restored = await backend.mirrorClockChanges([], localID: meta.id, dbDir: meta.dbDir)
        #expect(restored)
        let afterUndo = try await backend.searchQuery(query)
        #expect(afterUndo.items.map(\.id) == ["a"])
        let wall = await backend.allAssetSnapshot()
        #expect(wall.assets.last?.capturedAt == "2026-06-30T23:56:00Z")
    }

    @Test("Calendar grouping follows display time, while query dates remain absolute")
    func calendars() throws {
        var shanghai = Calendar(identifier: .gregorian)
        shanghai.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        #expect(CatalogTime.monthKey("2026-01-31T16:00:00.000Z", calendar: shanghai) == "2026-02")
        #expect(CatalogTime.monthKey("2026-01-31T15:59:59Z", calendar: shanghai) == "2026-01")
        let local = CatalogTime.localProjection("2026-07-01T00:03:00.000", calendar: shanghai)
        #expect(CatalogTime.instant(local) == CatalogTime.instant("2026-06-30T16:03:00Z"))
        let before = try #require(CatalogTime.exifDate("2026:11:01 01:59:45", offset: "-04:00"))
        let after = try #require(CatalogTime.exifDate("2026:11:01 01:00:15", offset: "-05:00"))
        #expect(after.timeIntervalSince(before) == 30)
        let range = try #require(CaptureRange(SearchFilters(dateFrom: "2026-06-30", dateTo: "2026-06-30")))
        #expect(range.contains("2026-07-01T00:59:59.999+01:00"))
        #expect(!range.contains("2026-07-01T01:00:00+01:00"))
    }
}
