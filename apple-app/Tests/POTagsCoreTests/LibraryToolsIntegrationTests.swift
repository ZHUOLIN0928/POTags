import Foundation
import Testing
@testable import POTagsCore

/// Opt in with POTAGS_TEST_DAEMON=/absolute/path/to/potagsd. No user library,
/// saved session, existing socket or geolocation photos are consulted.
@Suite("Library tools · real socket")
struct LibraryToolsIntegrationTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["POTAGS_TEST_DAEMON"] != nil))
    func roundTripAcrossRestart() async throws {
        let binary = try #require(ProcessInfo.processInfo.environment["POTAGS_TEST_DAEMON"])
        let fm = FileManager.default
        // Keep the Unix socket below Darwin's 104-byte sockaddr_un limit.
        let dir = URL(fileURLWithPath: "/private/tmp/potags-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let media = dir.appendingPathComponent("shoot")
        let output = dir.appendingPathComponent("delivery")
        for folder in [media, output] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let socket = dir.appendingPathComponent("engine.sock").path
        let reference = media.appendingPathComponent("phone.tiff")
        let target = media.appendingPathComponent("camera.tiff")
        let ref = image("Phone", "2026:07:01 00:03:00")
        let cam = image("Camera", "2026:06:30 23:56:00")
        try ref.write(to: reference)
        try cam.write(to: target)
        let client = UnixSocketRPCBackend(socketPath: socket)
        func launch() async throws -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = ["--db", dir.appendingPathComponent("test.sqlite").path, "--socket", socket]
            process.environment = ["HOME": dir.path, "TMPDIR": dir.path, "POTAGS_MODEL_DIR": dir.path]
            try process.run()
            for _ in 0..<150 {
                if (try? await client.systemPing()) != nil { return process }
                guard process.isRunning else { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            if process.isRunning { process.terminate(); process.waitUntilExit() }
            throw POTagsBackendError.invalidState("Test daemon did not start")
        }

        var process = try await launch()
        defer {
            if process.isRunning { process.terminate(); process.waitUntilExit() }
        }
        let library = try await client.libraryCreate(
            .init(name: "Two cameras", dbDir: dir.path, initialRootPaths: [media.path])
        ).libraryId
        let paths = [reference.path, target.path]
        let batch = try await client.editBatch(libraryId: library, targets: .paths(paths), action: .rate(4))
        let ratingID = try #require(batch.batchId)
        #expect(batch.changes.count == 2)

        let request = ClockRequest(
            libraryID: library, reference: .local(path: reference.path, byteSize: Int64(ref.count)),
            target: .local(path: target.path, byteSize: Int64(cam.count)),
            beforeMinutes: 0, afterMinutes: 2, utcOffsetMinutes: 0
        )
        let preview = try await client.clockPreview(request)
        #expect(preview.offsetMS == 420_000)
        let correction = try await client.clockApply(
            request, token: preview.token, selectedIDs: [preview.targetID],
            confirmDevice: true, confirmZone: true
        )
        #expect(correction.count == 1)
        let assets = try await client.assetsList(.init(libraryId: library, albumId: "smart-photos"))
        #expect(assets.items.count == 2)
        let lookup = Dictionary(uniqueKeysWithValues: assets.items.map { ($0.assetId, media.appendingPathComponent($0.primaryFilename).path) })
        let audit = try await client.backupAudit(libraryID: library, assets: assets.items, localPaths: lookup)
        #expect(audit.count == 2 && audit.allSatisfy { !$0.issues.isEmpty && !$0.copies.isEmpty })

        let job = try await client.startResumableExport(
            libraryId: library, selection: .originalPaths(paths), targetPath: output.path
        )
        for _ in 0..<150 {
            let jobs = try await client.listResumableExports(libraryId: library)
            if jobs.first?.isComplete == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let done = try await client.listResumableExports(libraryId: library)
        try #require(done.first?.done == 2)
        process.terminate()
        process.waitUntilExit()
        process = try await launch()

        let batches = try await client.previewBatchUndo(libraryId: library)
        #expect(batches.first?.eligible == 2)
        let reversed = try await client.undoBatch(libraryId: library, batchId: ratingID)
        #expect(reversed.changes.count == 2)
        let history = try await client.clockHistory(libraryID: library, includeProjection: true)
        #expect(history.batches.first?.id == correction.batchID)
        #expect(history.changes.count == 1)
        let reset = try await client.clockUndo(libraryID: library, batchID: correction.batchID)
        #expect(reset.count == 1)
        try await client.dismissExport(libraryId: library, exportId: job)
        let delivered = try fm.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
            .flatMap { try fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
            .map { try Data(contentsOf: $0) }
        #expect(delivered.count == 2 && Set(delivered) == [ref, cam])
        #expect(try Data(contentsOf: reference) == ref)
        #expect(try Data(contentsOf: target) == cam)
    }

    // Synthetic EXIF IFD: Make, Model, DateTimeOriginal, OffsetTimeOriginal and BodySerialNumber.
    private func image(_ model: String, _ timestamp: String) -> Data {
        var bytes = [UInt8](repeating: 0, count: 92)
        bytes[0..<8] = [73, 73, 42, 0, 8, 0, 0, 0]
        bytes[8] = 3
        bytes[50] = 3
        bytes[34..<46] = [105, 135, 4, 0, 1, 0, 0, 0, 50, 0, 0, 0]
        for (index, tag, value) in [
            (10, 0x010f, "Sample"), (22, 0x0110, model), (52, 0x9003, timestamp),
            (64, 0x9011, "+00:00"), (76, 0xa431, "body-" + model)
        ] {
            bytes[index] = UInt8(tag & 255)
            bytes[index + 1] = UInt8(tag >> 8)
            bytes[index + 2] = 2
            bytes[index + 4] = UInt8(value.utf8.count + 1)
            bytes[index + 8] = UInt8(bytes.count)
            bytes += Array(value.utf8) + [0]
        }
        return Data(bytes)
    }
}
