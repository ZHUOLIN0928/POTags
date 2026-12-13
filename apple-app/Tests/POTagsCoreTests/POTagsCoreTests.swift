import Foundation
import Testing
@testable import POTagsCore

/// 定位 `code/contracts/fixtures/` 目录（兼容主仓库与任意 Git Worktree）
private func resolveContractsFixturesDir() -> URL {
    let thisFile = URL(fileURLWithPath: #filePath)
    let codeRoot = thisFile
        .deletingLastPathComponent() // POTagsCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // apple-app
        .deletingLastPathComponent() // code (or worktree root)
    return codeRoot.appendingPathComponent("contracts/fixtures", isDirectory: true)
}

@Suite("Golden Fixtures Decoding")
struct GoldenFixturesDecodingTests {
    @Test("100% lossless decoding of sample_assets.json")
    func decodeSampleAssets() throws {
        let url = resolveContractsFixturesDir().appendingPathComponent("sample_assets.json")
        let data = try Data(contentsOf: url)
        let payload = try JSONDecoder().decode(AssetsFixturePayload.self, from: data)

        #expect(payload.fixtureVersion == "1.0.0")
        #expect(payload.libraryId == "lib-0001-main")
        #expect(payload.totalCount == 4)
        #expect(payload.items.count == 4)

        let livePhoto = payload.items[0]
        #expect(livePhoto.mediaKind == .livePhoto)
        #expect(livePhoto.files?.count == 2)
        #expect(livePhoto.files?[1].role == .liveVideo)
        #expect(livePhoto.hasOCRText == true)
        #expect(livePhoto.aiProvenanceKind == .cameraOriginal)

        let aiImage = payload.items[1]
        #expect(aiImage.aiProvenanceKind == .aiGenerated)
        #expect(aiImage.signals?.first?.payloadJson?.objectValue?["generator"]?.stringValue == "ComfyUI")

        let offlineC2PA = payload.items[2]
        #expect(offlineC2PA.isOnline == false)
        #expect(offlineC2PA.aiProvenanceKind == .c2paVerified)
        #expect(offlineC2PA.originLibraryId == "lib-0002-external-hdd-archive")
        #expect(offlineC2PA.files?.contains(where: { $0.role == .xmpSidecar }) == true)

        let pendingHash = payload.items[3]
        #expect(pendingHash.assetId.hasPrefix("temp:qh_"))
        #expect(pendingHash.hashState == .pending)
    }

    @Test("100% lossless decoding of sample_albums.json")
    func decodeSampleAlbums() throws {
        let url = resolveContractsFixturesDir().appendingPathComponent("sample_albums.json")
        let data = try Data(contentsOf: url)
        let payload = try JSONDecoder().decode(AlbumsFixturePayload.self, from: data)

        #expect(payload.fixtureVersion == "1.0.0")
        #expect(payload.smartAlbums.count == 4)
        #expect(payload.userAlbums.count == 2)
        #expect(payload.userAlbums[1].originLibraryId == "lib-0002-external-hdd-archive")
    }

    @Test("100% lossless decoding of sample_jobs.json")
    func decodeSampleJobs() throws {
        let url = resolveContractsFixturesDir().appendingPathComponent("sample_jobs.json")
        let data = try Data(contentsOf: url)
        let payload = try JSONDecoder().decode(JobsFixturePayload.self, from: data)

        #expect(payload.fixtureVersion == "1.0.0")
        #expect(payload.globalPolicy == .idleOnly)
        #expect(payload.overallProgress == 0.68)
        #expect(payload.resourceBudget?.memoryFootprintMb == 142)
        #expect(payload.jobs.count == 4)
        #expect(payload.jobs[1].status == .running)
        #expect(payload.jobs[3].status == .queued)
    }
}

private final class MockRPCTransport: RPCFrameTransport, @unchecked Sendable {
    var lastMethod: String?
    var lastFrameString: String?
    var responder: (String, Data) throws -> Data

    init(responder: @escaping (String, Data) throws -> Data) {
        self.responder = responder
    }

    func sendAndReceive(_ frame: Data) async throws -> Data {
        let str = String(decoding: frame, as: UTF8.self)
        lastFrameString = str
        #expect(str.hasSuffix("\n"))
        let obj = try JSONSerialization.jsonObject(with: frame) as? [String: Any]
        let method = obj?["method"] as? String ?? ""
        lastMethod = method
        return try responder(method, frame)
    }
}

@Suite("UnixSocketRPCBackend 16-Method Codec & Error Mapping")
struct UnixSocketRPCBackendTests {
    @Test("Verify all 16 canonical protocol_v1.json method names are covered")
    func allSixteenMethodsExist() {
        #expect(RPCMethodName.allCases.count == 16)
        let expected: Set<String> = [
            "system.ping",
            "library.create",
            "library.mount_root",
            "library.merge",
            "library.unmerge",
            "library.export_index",
            "library.import_remap",
            "assets.list",
            "assets.detail",
            "assets.upsert_signal",
            "search.query",
            "albums.list",
            "jobs.status",
            "jobs.set_policy",
            "export.create",
            "export.restore_encrypted"
        ]
        #expect(Set(RPCMethodName.allCases.map(\.rawValue)) == expected)
    }

    @Test("Encode NDJSON request and decode success response across key RPC methods")
    func roundtripRPCCalls() async throws {
        let transport = MockRPCTransport { method, _ in
            switch method {
            case "system.ping":
                return Data("{\"jsonrpc\":\"2.0\",\"id\":\"req-1\",\"result\":{\"engine_version\":\"0.1.0\",\"contract_version\":\"1.0.0\",\"uptime_sec\":42}}\n".utf8)
            case "jobs.set_policy":
                return Data("{\"jsonrpc\":\"2.0\",\"id\":\"req-2\",\"result\":{\"applied_policy\":\"immediate\"}}\n".utf8)
            case "export.create":
                return Data("{\"jsonrpc\":\"2.0\",\"id\":\"req-3\",\"result\":{\"job_id\":\"job-e1\",\"export_id\":\"exp-1\"}}\n".utf8)
            default:
                return Data("{\"jsonrpc\":\"2.0\",\"id\":\"req-x\",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}\n".utf8)
            }
        }

        let client = UnixSocketRPCBackend(transport: transport)

        let ping = try await client.systemPing()
        #expect(transport.lastMethod == "system.ping")
        #expect(ping.contractVersion == "1.0.0")
        #expect(ping.uptimeSec == 42)

        let policyRes = try await client.jobsSetPolicy(JobsSetPolicyParams(libraryId: "lib-1", policy: .immediate))
        #expect(transport.lastMethod == "jobs.set_policy")
        #expect(policyRes.appliedPolicy == .immediate)

        let expRes = try await client.exportCreate(
            ExportCreateParams(
                libraryId: "lib-1",
                assetIds: ["b3:abc"],
                mode: .encryptedArchive,
                targetPath: "/tmp/out.potagsenc",
                passphraseRef: "keychain://test"
            )
        )
        #expect(transport.lastMethod == "export.create")
        #expect(expRes.exportId == "exp-1")
    }

    @Test("Map standard RPC error codes (-32001..-32006) accurately")
    func decodeRPCErrorCodes() throws {
        let raw = Data("{\"jsonrpc\":\"2.0\",\"id\":\"req-9\",\"error\":{\"code\":-32005,\"message\":\"Bad passphrase\"}}\n".utf8)
        do {
            let _: ExportRestoreEncryptedResult = try JSONRPCCodec.decodeNDJSONResponse(raw)
            Issue.record("Expected RPC error to be thrown")
        } catch let error as POTagsBackendError {
            #expect(error == .rpc(code: .cryptoAuthFailed, rawCode: -32005, message: "Bad passphrase"))
        }
    }
}

@Suite("LocalInteractiveBackend State Machine")
struct LocalInteractiveBackendTests {
    @Test("Fixtures mode supports filtering, search, offline toggle, signal upsert, merge/unmerge and job policy")
    func interactiveStateMachineFlow() async throws {
        let backend = LocalInteractiveBackend()
        try await backend.loadGoldenFixtures(from: resolveContractsFixturesDir().path)

        let ping = try await backend.systemPing()
        #expect(ping.contractVersion == "1.0.0")

        let allAssets = try await backend.assetsList(AssetsListParams(libraryId: "lib-0001-main", limit: 100))
        #expect(allAssets.totalCount == 4)

        let aiOnly = try await backend.assetsList(AssetsListParams(libraryId: "lib-0001-main", aiProvenanceKind: .aiGenerated, limit: 100))
        #expect(aiOnly.totalCount == 1)

        let ocrSearch = try await backend.searchQuery(SearchQueryParams(libraryId: "lib-0001-main", query: "演武大桥", limit: 20))
        #expect(ocrSearch.totalMatched == 1)

        let targetId = "temp:qh_7710a9b8c7d6e5f4"
        let sigRes = try await backend.assetsUpsertSignal(
            AssetsUpsertSignalParams(
                assetId: targetId,
                signalType: "ocr_text",
                extractorName: "apple_vision_ocr",
                extractorVersion: "1.0",
                confidence: 0.98,
                textSummary: "图书馆借阅凭条 2026",
                payloadJson: .object(["lines": .array([.string("图书馆借阅凭条 2026")])])
            )
        )
        #expect(!sigRes.signalId.isEmpty)
        let afterSearch = try await backend.searchQuery(SearchQueryParams(libraryId: "lib-0001-main", query: "借阅凭条", limit: 20))
        #expect(afterSearch.totalMatched == 1)

        let roots = await backend.listWatchRoots()
        #expect(roots.count == 2)
        await backend.toggleRootOnline(rootId: "root-main-local")
        let onlineAfterToggle = try await backend.assetsList(AssetsListParams(libraryId: "lib-0001-main", onlineOnly: true, limit: 100))
        #expect(onlineAfterToggle.totalCount == 0)
        await backend.toggleRootOnline(rootId: "root-main-local")

        let mergeRes = try await backend.libraryMerge(
            LibraryMergeParams(targetLibraryId: "lib-0001-main", sourceLibraryDbPath: "/Volumes/Test/Kyoto.db")
        )
        #expect(mergeRes.importedAssets == 3)
        let countAfterMerge = try await backend.assetsList(AssetsListParams(libraryId: "lib-0001-main", limit: 100)).totalCount
        #expect(countAfterMerge == 7)

        let unmergeRes = try await backend.libraryUnmerge(
            LibraryUnmergeParams(targetLibraryId: "lib-0001-main", attachedLibraryId: mergeRes.attachedLibraryId)
        )
        #expect(unmergeRes.detachedAssets == 3)
        #expect(unmergeRes.detachedAlbums == 1)
        let countAfterUnmerge = try await backend.assetsList(AssetsListParams(libraryId: "lib-0001-main", limit: 100)).totalCount
        #expect(countAfterUnmerge == 4)

        let statusBeforeTick = try await backend.jobsStatus(JobsStatusParams(libraryId: "lib-0001-main"))
        let setPol = try await backend.jobsSetPolicy(JobsSetPolicyParams(libraryId: "lib-0001-main", policy: .immediate))
        #expect(setPol.appliedPolicy == .immediate)
        await backend.tickBackgroundJobs()
        let statusAfterTick = try await backend.jobsStatus(JobsStatusParams(libraryId: "lib-0001-main"))
        #expect(statusAfterTick.globalPolicy == .immediate)
        #expect(statusAfterTick.overallProgress > statusBeforeTick.overallProgress)

        let expRes = try await backend.exportCreate(
            ExportCreateParams(
                libraryId: "lib-0001-main",
                assetIds: [targetId],
                mode: .encryptedArchive,
                targetPath: "/tmp/out.potagsenc",
                passphraseRef: "keychain://demo"
            )
        )
        #expect(!expRes.jobId.isEmpty)
    }
}
