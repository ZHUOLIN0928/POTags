import Foundation
import Testing
@testable import POTagsCore

struct StreamingScanPriorityTests {
    @Test("LocalMediaScanner discovers newest files first and emits streaming batches")
    func newestFirstAndStreamingBatches() async throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("potags-stream-scan-\(UUID().uuidString)")
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Minimal 1x1 valid PNG bytes
        let tinyPNG = Data([
            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
            0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
            0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41,
            0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
            0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D,
            0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
            0x44, 0xAE, 0x42, 0x60, 0x82
        ])

        let olderURL = tempDir.appendingPathComponent("a_older.png")
        let newerURL = tempDir.appendingPathComponent("z_newer.png")
        var newerBytes = tinyPNG
        newerBytes.append(contentsOf: [0x00, 0x01, 0x02, 0x03])
        try tinyPNG.write(to: olderURL)
        try newerBytes.write(to: newerURL)

        let olderDate = Date(timeIntervalSince1970: 1_700_000_000)
        let newerDate = Date(timeIntervalSince1970: 1_760_000_000)
        try fm.setAttributes([.modificationDate: olderDate], ofItemAtPath: olderURL.path)
        try fm.setAttributes([.modificationDate: newerDate], ofItemAtPath: newerURL.path)

        let batchRecorder = BatchRecorder()
        let scanner = LocalMediaScanner()
        let scanned = await scanner.scanDirectoryReadOnly(
            rootURL: tempDir,
            rootId: "root-stream",
            libraryId: "lib-stream",
            onBatch: { batch in
                batchRecorder.append(batch.map(\.summary.primaryFilename))
            }
        )

        #expect(scanned.count == 2)
        #expect(scanned.first?.summary.primaryFilename == "z_newer.png")
        #expect(batchRecorder.allFilenames().first == "z_newer.png")
        #expect(batchRecorder.allFilenames().count == 2)

        // Ensure LocalInteractiveBackend deduplicates cleanly when streaming batches arrive
        let backend = LocalInteractiveBackend()
        let dbDir = tempDir.appendingPathComponent("db").path
        let created = await backend.loadLocalDirectories(
            libraryName: "StreamTest",
            dbDir: dbDir,
            rootPaths: [tempDir.path],
            onBatchReady: {}
        )
        let list = try await backend.assetsList(AssetsListParams(libraryId: created.libraryId, limit: 20))
        #expect(list.items.count == 2)
    }
}

private final class BatchRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []

    func append(_ items: [String]) {
        lock.lock()
        names.append(contentsOf: items)
        lock.unlock()
    }

    func allFilenames() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return names
    }
}
