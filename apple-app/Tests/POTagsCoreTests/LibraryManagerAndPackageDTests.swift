import Foundation
import Testing
@testable import POTagsCore

private final class PackageDMockTransport: RPCFrameTransport, @unchecked Sendable {
    var lastMethod: String?
    var responder: (String, Data) throws -> Data

    init(responder: @escaping (String, Data) throws -> Data) {
        self.responder = responder
    }

    func sendAndReceive(_ frame: Data) async throws -> Data {
        let obj = try JSONSerialization.jsonObject(with: frame) as? [String: Any]
        let method = obj?["method"] as? String ?? ""
        lastMethod = method
        return try responder(method, frame)
    }
}

@Suite("Multi-Library Registry, Deterministic Socket Paths & Package D RPCs")
struct LibraryManagerAndPackageDTests {
    @Test("Deterministic per-library socket path stays well below 104-byte Unix limit")
    func deterministicSocketPath() {
        let longExternalDir = "/Volumes/ExternalDrive/Archive/2026/Very/Deeply/Nested/PhotoLibraryDirectory/For/Testing/LongPaths/Main"
        let sockA = POTagsDaemonPaths.socketPath(forDbDir: longExternalDir)
        let sockB = POTagsDaemonPaths.socketPath(forDbDir: longExternalDir + "/")
        let sockOther = POTagsDaemonPaths.socketPath(forDbDir: "/Volumes/ExternalDrive/POTags/LibraryB")

        #expect(sockA == sockB)
        #expect(sockA != sockOther)
        #expect(sockA.hasPrefix("/tmp/potagsd-"))
        #expect(sockA.hasSuffix(".sock"))
        #expect(sockA.utf8.count == 26)
        #expect(sockA.utf8.count < 104)
    }

    @Test("LibraryDirectoryInspector detects missing dir, missing sqlite, unmounted volume, and healthy state")
    func evaluateLibraryHealthStates() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("potags-lib-health-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // 1. Directory missing
        #expect(LibraryDirectoryInspector.evaluateHealth(forDbDir: tempRoot.path) == .directoryMissing)

        // 2. Directory exists, potags.sqlite missing
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        #expect(LibraryDirectoryInspector.evaluateHealth(forDbDir: tempRoot.path) == .databaseMissing)

        // 3. Directory + potags.sqlite exists -> healthy
        let dbFile = tempRoot.appendingPathComponent("potags.sqlite")
        fm.createFile(atPath: dbFile.path, contents: Data())
        #expect(LibraryDirectoryInspector.evaluateHealth(forDbDir: tempRoot.path) == .healthy)

        // 4. Unmounted external volume -> volumeOffline
        let offlineHealth = LibraryDirectoryInspector.evaluateHealth(forDbDir: "/Volumes/__POTAGS_UNMOUNTED_DRIVE_TEST__/MainLib")
        #expect(offlineHealth == .volumeOffline(volumeName: "__POTAGS_UNMOUNTED_DRIVE_TEST__"))
    }

    @Test("LibraryRegistryStore persists multi-library list and purges legacy libraryMap.v1")
    func libraryRegistryPersistenceAndLegacyPurge() {
        let suiteName = "potags.test.registry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(["oldRoot": "old-lib-id"], forKey: LibraryRegistryStore.legacyDaemonLibMapKey)
        let store = LibraryRegistryStore(defaults: defaults)
        store.purgeLegacyDaemonLibraryMap()
        #expect(defaults.object(forKey: LibraryRegistryStore.legacyDaemonLibMapKey) == nil)

        _ = store.upsert(name: "主库", dbDir: "/tmp/potags-a", rootPaths: ["/tmp/photos-a"], assetCount: 120, markActive: true)
        _ = store.upsert(name: "旅拍库", dbDir: "/tmp/potags-b", rootPaths: ["/tmp/photos-b"], assetCount: 45, markActive: true)

        let records = store.loadRecords()
        #expect(records.count == 2)
        #expect(store.loadActiveDbDir() == POTagsDaemonPaths.standardizeDirectory("/tmp/potags-b"))

        let afterRemove = store.remove(dbDir: "/tmp/potags-b")
        #expect(afterRemove.count == 1)
        #expect(afterRemove[0].name == "主库")
        #expect(store.loadActiveDbDir() == POTagsDaemonPaths.standardizeDirectory("/tmp/potags-a"))
    }

    @Test("Decode Package D library.list, list_roots, rescan, remove_root, and detail abs_path")
    func packageDLibraryAndAbsPathRPCs() async throws {
        let transport = PackageDMockTransport { method, _ in
            switch method {
            case "system.ping":
                return Data("""
                {"jsonrpc":"2.0","id":"1","result":{"engine_version":"potagsd/0.1.0","contract_version":"1.0.0","uptime_sec":9,"db_path":"/Volumes/ExternalDrive/LibA/potags.sqlite"}}
                """.utf8)
            case "library.list":
                return Data("""
                {"jsonrpc":"2.0","id":"2","result":{"db_path":"/Volumes/ExternalDrive/LibA/potags.sqlite","default_library_id":"lib-real-01","libraries":[{"library_id":"lib-real-01","name":"外置主库","is_primary":true,"merge_state":"active","asset_count":686,"root_count":2}]}}
                """.utf8)
            case "library.list_roots":
                return Data("""
                {"jsonrpc":"2.0","id":"3","result":{"roots":[{"root_id":"root-1","origin_library_id":"lib-real-01","display_name":"TripA","abs_path":"/Volumes/ExternalDrive/Photos/TripA","is_online":true,"auto_ingest_new":true,"last_seen_at":"2026-12-13T09:00:00Z","asset_count":320}]}}
                """.utf8)
            case "library.rescan_root":
                return Data("""
                {"jsonrpc":"2.0","id":"4","result":{"library_id":"lib-real-01","added_assets":5,"marked_missing":1,"recovered_files":2}}
                """.utf8)
            case "library.remove_root":
                return Data("""
                {"jsonrpc":"2.0","id":"5","result":{"removed_root_id":"root-1","removed_assets":320}}
                """.utf8)
            case "assets.detail":
                return Data("""
                {"jsonrpc":"2.0","id":"6","result":{"asset":{"asset_id":"b3:dup1","origin_library_id":"lib-real-01","media_kind":"photo","primary_filename":"IMG_0001.JPG","captured_at":"2026-12-13T10:00:00Z","imported_at":"2026-12-13T10:01:00Z","is_favorite":false,"rating":0,"is_online":true,"hash_state":"verified","ai_provenance_kind":"camera_original"},"files":[{"file_id":"f-1","rel_path":"IMG_0001.JPG","role":"primary","mime_type":"image/jpeg","byte_size":1024,"hash_state":"verified","root_id":"root-1","root_abs_path":"/Volumes/ExternalDrive/Photos/TripA","abs_path":"/Volumes/ExternalDrive/Photos/TripA/IMG_0001.JPG","is_online":true}],"signals":[]}}
                """.utf8)
            case "search.query":
                return Data("""
                {"jsonrpc":"2.0","id":"7","result":{"items":[{"asset_id":"b3:vid1","origin_library_id":"lib-real-01","media_kind":"video","primary_filename":"CLIP_01.MOV","captured_at":null,"imported_at":"2026-12-13T10:01:00Z","duration_ms":25000,"is_favorite":false,"rating":0,"is_online":true,"hash_state":"verified","ai_provenance_kind":"camera_original","matched_segment":{"start_ms":6200,"end_ms":9500,"source":"asr_transcript","snippet":"晚霞和跨江大桥"}}],"total_matched":1}}
                """.utf8)
            default:
                return Data("{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}\n".utf8)
            }
        }

        let client = UnixSocketRPCBackend(transport: transport)

        let ping = try await client.systemPing()
        #expect(ping.dbPath == "/Volumes/ExternalDrive/LibA/potags.sqlite")

        let libs = try await client.libraryList()
        #expect(libs.defaultLibraryId == "lib-real-01")
        #expect(libs.libraries.first?.assetCount == 686)

        let roots = try await client.libraryListRoots(LibraryListRootsParams(libraryId: "lib-real-01"))
        #expect(roots.roots.count == 1)
        #expect(roots.roots[0].absPath == "/Volumes/ExternalDrive/Photos/TripA")
        #expect(roots.roots[0].toWatchRootInfo().assetCount == 320)

        let rescan = try await client.libraryRescanRoot(LibraryRescanRootParams(libraryId: "lib-real-01", rootId: "root-1"))
        #expect(rescan.addedAssets == 5)
        #expect(rescan.recoveredFiles == 2)

        let removed = try await client.libraryRemoveRoot(LibraryRemoveRootParams(libraryId: "lib-real-01", rootId: "root-1"))
        #expect(removed.removedRootId == "root-1")

        let detail = try await client.assetsDetail(AssetsDetailParams(assetId: "b3:dup1"))
        #expect(detail.files.first?.absPath == "/Volumes/ExternalDrive/Photos/TripA/IMG_0001.JPG")
        #expect(detail.files.first?.rootAbsPath == "/Volumes/ExternalDrive/Photos/TripA")
        #expect(detail.files.first?.isOnline == true)
        let file = "/Volumes/ExternalDrive/Photos/TripA/IMG_0001.JPG"
        #expect(DaemonLibraryBinding.matches(detail, assetId: "b3:dup1", filePath: file))
        #expect(!DaemonLibraryBinding.matches(detail, assetId: "b3:dup2", filePath: file))
        #expect(!DaemonLibraryBinding.matches(detail, assetId: "b3:dup1", filePath: file.replacingOccurrences(of: "TripA", with: "TripB")))

        let search = try await client.searchQuery(SearchQueryParams(libraryId: "lib-real-01", query: "跨江大桥"))
        #expect(search.items.first?.matchedSegment?.startMs == 6200)
        #expect(search.items.first?.matchedSegment?.source == "asr_transcript")
    }

    @Test("Live potagsd multi-library isolation, library.list/list_roots, and duplicate-filename abs_path disambiguation")
    func livePotagsdMultiLibraryAndAbsPathIntegration() async throws {
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        let target = env["CARGO_TARGET_DIR"].map { $0 + "/debug/potagsd" }
        guard let binaryPath = env["POTAGS_TEST_DAEMON_BIN"] ?? target else { return }
        try #require(fm.isExecutableFile(atPath: binaryPath), "Build potagsd before running the socket test")

        let tempBase = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("potags-live-e2e-\(UUID().uuidString)", isDirectory: true)
        let libADir = tempBase.appendingPathComponent("LibA", isDirectory: true)
        let libBDir = tempBase.appendingPathComponent("LibB", isDirectory: true)
        let folder1 = tempBase.appendingPathComponent("Folder1", isDirectory: true)
        let folder2 = tempBase.appendingPathComponent("Folder2", isDirectory: true)
        try fm.createDirectory(at: libADir, withIntermediateDirectories: true)
        try fm.createDirectory(at: libBDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: folder1, withIntermediateDirectories: true)
        try fm.createDirectory(at: folder2, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempBase) }

        // Create two distinct images with identical filename IMG_0001.JPG in two folders
        let img1Path = folder1.appendingPathComponent("IMG_0001.JPG").path
        let img2Path = folder2.appendingPathComponent("IMG_0001.JPG").path
        let jpegStub1 = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x01, 0xFF, 0xD9])
        let jpegStub2 = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x02, 0x02, 0x02, 0xFF, 0xD9])
        try jpegStub1.write(to: URL(fileURLWithPath: img1Path))
        try jpegStub2.write(to: URL(fileURLWithPath: img2Path))

        func spawnDaemon(dbDir: String) throws -> (Process, String, String) {
            let dbPath = POTagsDaemonPaths.databaseFilePath(forDbDir: dbDir)
            let sockPath = POTagsDaemonPaths.socketPath(forDbDir: dbDir)
            let logPath = POTagsDaemonPaths.logFilePath(forDbDir: dbDir)
            fm.createFile(atPath: logPath, contents: nil)
            let logHandle = FileHandle(forWritingAtPath: logPath)!
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binaryPath)
            proc.currentDirectoryURL = URL(fileURLWithPath: dbDir, isDirectory: true)
            proc.arguments = ["--db", "./potags.sqlite", "--socket", sockPath]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = logHandle
            proc.standardError = logHandle
            try proc.run()
            return (proc, sockPath, dbPath)
        }

        // 1. Boot potagsd for LibA
        let (procA, sockA, dbA) = try spawnDaemon(dbDir: libADir.path)
        defer {
            if procA.isRunning { procA.terminate(); procA.waitUntilExit() }
            try? fm.removeItem(atPath: sockA)
        }
        let clientA = UnixSocketRPCBackend(socketPath: sockA, timeoutSeconds: 3.0)
        var pingA: SystemPingResult?
        for _ in 0..<25 {
            if let p = try? await clientA.systemPing() { pingA = p; break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        #expect(pingA != nil)
        #expect(POTagsDaemonPaths.standardizeFile(pingA?.dbPath ?? "") == POTagsDaemonPaths.standardizeFile(dbA))

        let emptyListA = try await clientA.libraryList()
        #expect(emptyListA.defaultLibraryId == nil)

        let created = try await clientA.libraryCreate(
            LibraryCreateParams(name: "独立库A", dbDir: libADir.path, initialRootPaths: [folder1.path, folder2.path])
        )
        let listA = try await clientA.libraryList()
        #expect(listA.defaultLibraryId == created.libraryId)

        let rootsA = try await clientA.libraryListRoots(LibraryListRootsParams(libraryId: created.libraryId))
        #expect(rootsA.roots.count == 2)

        let binding = try DaemonLibraryBinding(ping: #require(pingA), listing: listA)
        #expect(binding.library.libraryId == created.libraryId)
        let assetsA = try await clientA.assetsList(AssetsListParams(libraryId: binding.library.libraryId, limit: 50))
        #expect(assetsA.items.count == 2)

        var absPaths: Set<String> = []
        for item in assetsA.items {
            let detail = try await clientA.assetsDetail(AssetsDetailParams(assetId: item.assetId))
            if let raw = detail.files.first?.absPath {
                absPaths.insert(POTagsDaemonPaths.standardizeFile(raw))
            }
        }
        #expect(absPaths.contains(POTagsDaemonPaths.standardizeFile(img1Path)))
        #expect(absPaths.contains(POTagsDaemonPaths.standardizeFile(img2Path)))

        let first = try #require(assetsA.items.first)
        let change = try await clientA.assetsUpdate(AssetsUpdateParams(assetId: first.assetId, isFavorite: true, rating: 4))
        #expect(change.asset.isFavorite)
        let persisted = try await clientA.assetsDetail(AssetsDetailParams(assetId: first.assetId))
        #expect(persisted.asset.rating == 4)
        #expect(persisted.asset.isFavorite)
        let second = try #require(assetsA.items.last)
        let untouched = try await clientA.assetsDetail(AssetsDetailParams(assetId: second.assetId))
        #expect(!untouched.asset.isFavorite)
        #expect(untouched.asset.rating == 0)

        // Read-only SQLite inspector should read LibA cleanly
        let inspectedA = LibraryDirectoryInspector.inspectReadOnly(dbDir: libADir.path)
        #expect(inspectedA?.libraryId == created.libraryId)
        #expect(inspectedA?.name == "独立库A")
        #expect(inspectedA?.roots.count == 2)

        // 2. Terminate LibA potagsd and boot completely isolated LibB
        procA.terminate()
        procA.waitUntilExit()
        try? fm.removeItem(atPath: sockA)

        let (procB, sockB, dbB) = try spawnDaemon(dbDir: libBDir.path)
        defer {
            if procB.isRunning { procB.terminate(); procB.waitUntilExit() }
            try? fm.removeItem(atPath: sockB)
        }
        let clientB = UnixSocketRPCBackend(socketPath: sockB, timeoutSeconds: 3.0)
        var pingB: SystemPingResult?
        for _ in 0..<25 {
            if let p = try? await clientB.systemPing() { pingB = p; break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        #expect(pingB != nil)
        #expect(POTagsDaemonPaths.standardizeFile(pingB?.dbPath ?? "") == POTagsDaemonPaths.standardizeFile(dbB))
        let listB = try await clientB.libraryList()
        #expect(listB.defaultLibraryId == nil)
        #expect(listB.libraries.isEmpty)
    }

    @Test("DaemonJobAggregator merges duplicate queued and running rows for the same jobType")
    func aggregateDuplicateDaemonJobRows() {
        let newestQueued = BackgroundJob(
            jobId: "job-new",
            jobType: "semantic_embed",
            title: "SigLIP2 开放语义向量",
            status: .queued,
            schedulePolicy: .immediate,
            totalItems: 4245,
            processedItems: 0,
            failedItems: 0,
            currentItemLabel: "排队中",
            updatedAt: "2026-12-13T10:31:06Z"
        )
        let olderRunning = BackgroundJob(
            jobId: "job-old",
            jobType: "semantic_embed",
            title: "SigLIP2 开放语义向量",
            status: .running,
            schedulePolicy: .immediate,
            totalItems: 714,
            processedItems: 173,
            failedItems: 0,
            currentItemLabel: "SigLIP2 开放语义向量",
            updatedAt: "2026-12-13T10:31:56Z"
        )
        let agg = DaemonJobAggregator.aggregateByType([newestQueued, olderRunning])
        let sem = agg["semantic_embed"]
        #expect(sem != nil)
        #expect(sem?.status == .running)
        #expect(sem?.processedItems == 173)
        #expect(sem?.totalItems == 4959)
    }
}
