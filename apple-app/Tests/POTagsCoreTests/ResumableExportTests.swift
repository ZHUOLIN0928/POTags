import Foundation
import Testing
@testable import POTagsCore

private struct ExportTransport: RPCFrameTransport {
    let method: String
    let params: [String: JSONValue]

    func sendAndReceive(_ frame: Data) async throws -> Data {
        let request = try JSONDecoder().decode([String: JSONValue].self, from: frame)
        #expect(request["method"]?.stringValue == method)
        #expect(request["params"]?.objectValue == params)
        let result: String
        if method == "export.list_resumable" {
            let url = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("contracts/fixtures/sample_resumable_exports.json")
            result = try String(contentsOf: url, encoding: .utf8)
                .replacingOccurrences(of: "\n", with: "")
        } else {
            result = #"{"export_id":"export-1"}"#
        }
        return Data(#"{"jsonrpc":"2.0","id":"req-1","result":\#(result)}"#.utf8)
    }
}

@Suite("Cross-drive original export")
struct ResumableExportTests {
    @Test("Send logical IDs or exact mirror paths, never both")
    func selectors() async throws {
        for local in [false, true] {
            let key = local ? "source_paths" : "asset_ids"
            let values = local ? ["/Volumes/B/IMG.jpg"] : ["b3:primary"]
            let transport = ExportTransport(method: "export.start_resumable", params: [
                "library_id": .string("lib"), "target_path": .string("/out"),
                key: .array(values.map { .string($0) })
            ])
            let client = UnixSocketRPCBackend(transport: transport)
            let id = try await client.startResumableExport(
                libraryId: "lib", selection: local ? .originalPaths(values) : .assets(values), targetPath: "/out"
            )
            #expect(id == "export-1")
        }
    }

    @Test("Decode partial progress; resume and dismiss are scoped to the original library")
    func resume() async throws {
        let transport = ExportTransport(method: "export.list_resumable", params: ["library_id": .string("lib")])
        let items = try await UnixSocketRPCBackend(transport: transport).listResumableExports(libraryId: "lib")
        let item = try #require(items.first)
        #expect(item.done == 2 && item.offline == 1 && item.conflict == 1)
        #expect(!item.running && !item.isComplete)
        let params: [String: JSONValue] = ["library_id": .string("lib"), "export_id": .string("export-1")]
        let resume = UnixSocketRPCBackend(transport: ExportTransport(method: "export.resume", params: params))
        try await resume.resumeExport(libraryId: "lib", exportId: item.id)
        let dismiss = UnixSocketRPCBackend(transport: ExportTransport(method: "export.dismiss", params: params))
        try await dismiss.dismissExport(libraryId: "lib", exportId: item.id)
    }

    @Test("Local selection retains an unplugged original but not a private one")
    func localOfflineSelection() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let image = base.appendingPathComponent("photo.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xFE, 0x00, 0x03, 0x41, 0xFF, 0xD9]).write(to: image)
        let backend = LocalInteractiveBackend()
        let library = await backend.loadLocalDirectories(
            libraryName: "Offline", dbDir: base.path, rootPaths: [base.path]
        )
        let rootId = try #require(library.watchRootIds.first)
        let result = try await backend.assetsList(AssetsListParams(libraryId: library.libraryId, limit: 10))
        let id = try #require(result.items.first?.assetId)
        let before = try await backend.indexedExportPaths(for: [id])
        await backend.toggleRootOnline(rootId: rootId)
        let online = await backend.allOnlineFilePaths()
        #expect(online[id] == nil)
        let offline = try await backend.indexedExportPaths(for: [id])
        #expect(offline == before && offline.count == 1)
        await backend.markAssetsVaulted([id], vaulted: true)
        do {
            _ = try await backend.indexedExportPaths(for: [id])
            Issue.record("Private asset unexpectedly remained exportable")
        } catch let error as POTagsBackendError {
            #expect(!error.localizedDescription.isEmpty)
        }
    }
}
