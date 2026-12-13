import Foundation
import Testing
@testable import POTagsCore

private struct ManualBatchTransport: RPCFrameTransport {
    func sendAndReceive(_ frame: Data) async throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("contracts/fixtures/sample_batch_undo.json")
        let fixtures = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: url))
        let request = try JSONDecoder().decode([String: JSONValue].self, from: frame)
        let method = try #require(request["method"]?.stringValue)
        let params = try #require(request["params"]?.objectValue)
        #expect(params["library_id"] == .string("lib"))
        if method == "assets.batch_edit" {
            #expect(params["paths"] == .array([.string("/offline/west/same.jpg"), .string("/offline/east/same.jpg")]))
            #expect(params["asset_ids"] == nil)
            #expect(params["rating"] == .number(1))
            #expect(params["tag"] == nil)
        } else if method == "assets.batch_undo" {
            #expect(params["batch_id"] == .string("batch-1"))
        }
        let result = try #require(fixtures[method])
        return try JSONEncoder().encode(JSONValue.object([
            "jsonrpc": .string("2.0"), "id": .string("1"), "result": result
        ]))
    }
}

@Suite("Manual batch edits")
struct ManualBatchTests {
    @Test("The socket client preserves changed fields, exact paths and preview exclusions")
    func batchRoundTrip() async throws {
        let backend = UnixSocketRPCBackend(transport: ManualBatchTransport())
        let edited = try await backend.editBatch(
            libraryId: "lib", targets: .paths(["/offline/west/same.jpg", "/offline/east/same.jpg"]),
            action: .rate(1)
        )
        #expect(edited.changes.count == 2)
        let items = try await backend.previewBatchUndo(libraryId: "lib")
        let preview = try #require(items.first)
        #expect(preview.id == edited.batchId)
        #expect(preview.eligible == 1)
        #expect(preview.restoreCounts == ["4": 1])
        let undo = try await backend.undoBatch(libraryId: "lib", batchId: preview.id)
        #expect(undo.skipped == 1)
        #expect(undo.changes.first?.afterValue == 4)
    }

    @Test("Ratings and unrelated user tags survive reopening without leaking into a different cache")
    func restoreRatingCache() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = LocalAnalysisCacheStore(directoryPath: dir.path)
        let note = CachedUserTagRecord(tags: ["trip"], note: "original")
        await cache.storeManualEdits(directory: dir.path, ratings: ["k": 4], records: ["k": note])
        await cache.storeManualEdits(directory: dir.path + "/other", ratings: ["k": 1], records: [:])
        let reopened = LocalAnalysisCacheStore(directoryPath: dir.path)
        let ratings = await reopened.batchRatings(for: [(assetId: "a", fileKey: "k")])
        let restored = await reopened.userTagRecord(for: "k")
        #expect(ratings == ["a": 4])
        #expect(restored == note)
    }
}
