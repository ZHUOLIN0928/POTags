import Foundation
import Testing
@testable import POTagsCore

struct LaneAStorageTests {
    private func makeTempMediaDir(count: Int) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("potags-lane-a-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        let data = Data(base64Encoded: pngBase64)!
        for idx in 0..<count {
            var uniqueData = data
            uniqueData.append(contentsOf: [UInt8(idx + 1), 0xA5, 0x5A, UInt8(count)])
            try uniqueData.write(to: dir.appendingPathComponent("img_\(idx).png"))
        }
        return dir
    }

    @Test("mountRootStreaming registers watch root immediately and indexes files in background")
    func mountRootStreamingRegistersImmediately() async throws {
        let dir = try makeTempMediaDir(count: 3)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = LocalInteractiveBackend()
        let empty = await backend.loadLocalDirectories(libraryName: "测试库", dbDir: dir.path, rootPaths: [])
        let flag = DoneFlag()

        let mount = try await backend.mountRootStreaming(
            LibraryMountRootParams(libraryId: empty.libraryId, absPath: dir.path, displayName: "外置盘测试"),
            onComplete: { _ in flag.markDone() }
        )
        let immediateRoots = await backend.watchRoots
        #expect(immediateRoots.count == 1)
        #expect(immediateRoots.first?.rootId == mount.rootId)

        var waited = 0
        while !flag.isDone && waited < 100 {
            try await Task.sleep(nanoseconds: 50_000_000)
            waited += 1
        }
        #expect(flag.isDone)
        try await Task.sleep(nanoseconds: 100_000_000)
        let afterRoots = await backend.watchRoots
        #expect(afterRoots.first?.assetCount == 3)
        let list = try await backend.assetsList(AssetsListParams(libraryId: empty.libraryId, limit: 20))
        #expect(list.totalCount == 3)
    }

    @Test("clearAllIndex clears watch roots, assets, and jobs without deleting disk originals")
    func clearAllIndexPreservesDiskOriginals() async throws {
        let dir = try makeTempMediaDir(count: 2)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = LocalInteractiveBackend()
        let created = await backend.loadLocalDirectories(libraryName: "清空测试", dbDir: dir.path, rootPaths: [dir.path])
        let before = try await backend.assetsList(AssetsListParams(libraryId: created.libraryId, limit: 20))
        #expect(before.totalCount == 2)

        await backend.clearAllIndex()

        let rootsAfter = await backend.watchRoots
        #expect(rootsAfter.isEmpty)
        let listAfter = try await backend.assetsList(AssetsListParams(libraryId: created.libraryId, limit: 20))
        #expect(listAfter.totalCount == 0)
        let jobs = try await backend.jobsStatus(JobsStatusParams(libraryId: created.libraryId))
        #expect(!jobs.jobs.contains { $0.status == .running || $0.status == .queued })
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("img_0.png").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("img_1.png").path))
    }

    @Test("removeWatchRoot cancels in-flight streaming batches and resets jobs to zero when last root is removed")
    func removeWatchRootCancelsStreamingAndResetsJobs() async throws {
        let dir = try makeTempMediaDir(count: 6)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = LocalInteractiveBackend()
        let empty = await backend.loadLocalDirectories(libraryName: "移出测试", dbDir: dir.path, rootPaths: [])
        let mount = try await backend.mountRootStreaming(
            LibraryMountRootParams(libraryId: empty.libraryId, absPath: dir.path, displayName: "外置盘")
        )
        await backend.removeWatchRoot(rootId: mount.rootId)
        try await Task.sleep(nanoseconds: 200_000_000)

        let rootsAfter = await backend.watchRoots
        #expect(rootsAfter.isEmpty)
        let listAfter = try await backend.assetsList(AssetsListParams(libraryId: empty.libraryId, limit: 50))
        #expect(listAfter.totalCount == 0)
        let jobs = try await backend.jobsStatus(JobsStatusParams(libraryId: empty.libraryId))
        #expect(!jobs.jobs.contains { $0.status == .running || $0.status == .queued })
        #expect(jobs.jobs.allSatisfy { $0.totalItems == 0 })
    }

    @Test("LibraryClearIndexParams and LibraryClearIndexResult round-trip JSON")
    func clearIndexRPCModelsRoundTripJSON() throws {
        let params = LibraryClearIndexParams(libraryId: "lib-123")
        let encodedParams = try JSONEncoder().encode(params)
        let obj = try JSONSerialization.jsonObject(with: encodedParams) as? [String: Any]
        #expect(obj?["library_id"] as? String == "lib-123")

        let rawResult = #"{"library_id":"lib-123","removed_roots":2,"removed_assets":150,"cleared_jobs":5}"#.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(LibraryClearIndexResult.self, from: rawResult)
        #expect(decoded.libraryId == "lib-123")
        #expect(decoded.removedRoots == 2)
        #expect(decoded.removedAssets == 150)
        #expect(decoded.clearedJobs == 5)
    }

    @Test("AssetSummary decodes primary_abs_path and remains backwards compatible when omitted")
    func assetSummaryDecodesPrimaryAbsPath() throws {
        let withPath = #"""
        {
            "asset_id": "asset-1",
            "origin_library_id": "lib-1",
            "media_kind": "photo",
            "primary_filename": "IMG_0001.JPG",
            "captured_at": "2026-12-01T10:00:00Z",
            "imported_at": "2026-12-01T10:00:00Z",
            "width": 4000,
            "height": 3000,
            "duration_ms": null,
            "location_label": null,
            "camera_make": "Apple",
            "camera_model": "iPhone",
            "thumb_rel_path": "thumbs/0123456789abcdef01234567.jpg",
            "primary_abs_path": "/Volumes/ZHUOLIN/Photos/IMG_0001.JPG",
            "is_favorite": false,
            "rating": 0,
            "is_online": true,
            "hash_state": "verified",
            "ai_provenance_kind": "camera_original"
        }
        """#.data(using: .utf8)!
        let decodedWithPath = try JSONDecoder().decode(AssetSummary.self, from: withPath)
        #expect(decodedWithPath.primaryAbsPath == "/Volumes/ZHUOLIN/Photos/IMG_0001.JPG")

        let withoutPath = #"""
        {
            "asset_id": "asset-2",
            "origin_library_id": "lib-1",
            "media_kind": "photo",
            "primary_filename": "IMG_0002.JPG",
            "captured_at": null,
            "imported_at": "2026-12-01T10:00:00Z",
            "width": null,
            "height": null,
            "duration_ms": null,
            "location_label": null,
            "camera_make": null,
            "camera_model": null,
            "thumb_rel_path": null,
            "is_favorite": false,
            "rating": 0,
            "is_online": true,
            "hash_state": "pending",
            "ai_provenance_kind": "unknown"
        }
        """#.data(using: .utf8)!
        let decodedWithoutPath = try JSONDecoder().decode(AssetSummary.self, from: withoutPath)
        #expect(decodedWithoutPath.primaryAbsPath == nil)
    }

    @Test("tickBackgroundJobs never completes 0/0 empty jobs")
    func tickBackgroundJobsSkipsEmptyJobs() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("potags-empty-tick-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let backend = LocalInteractiveBackend()
        let created = await backend.loadLocalDirectories(libraryName: "空库测试", dbDir: dir.path, rootPaths: [])
        _ = try await backend.jobsSetPolicy(JobsSetPolicyParams(libraryId: created.libraryId, policy: .immediate))
        let completed = await backend.tickBackgroundJobs()
        #expect(completed.isEmpty)
        let status = try await backend.jobsStatus(JobsStatusParams(libraryId: created.libraryId))
        #expect(!status.jobs.contains { $0.totalItems == 0 && $0.status == .completed })
    }
}

private final class DoneFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func markDone() {
        lock.lock(); defer { lock.unlock() }
        done = true
    }
    var isDone: Bool {
        lock.lock(); defer { lock.unlock() }
        return done
    }
}
