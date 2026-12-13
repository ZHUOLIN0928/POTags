import Foundation
import Testing
@testable import POTagsCore

private struct BackupTransport: RPCFrameTransport {
    let local: Bool
    let truncated: Bool

    func sendAndReceive(_ frame: Data) async throws -> Data {
        let request = try #require(try JSONSerialization.jsonObject(with: frame) as? [String: Any])
        #expect(request["method"] as? String == "assets.backup_audit")
        let params = try #require(request["params"] as? [String: Any])
        #expect(params["library_id"] as? String == "actual-library")
        let items = try #require(params["items"] as? [[String: Any]])
        #expect(items.count == 1)
        let item = try #require(items.first)
        #expect(item["live_photo"] as? Bool == true)
        if local {
            #expect(item["primary_path"] as? String == "/test/Exact/IMG.jpg")
            #expect(item["asset_id"] == nil)
        } else {
            #expect(item["asset_id"] as? String == "daemon-id")
            #expect(item["primary_path"] == nil)
        }
        if truncated { return Data(#"{"jsonrpc":"2.0","result":{"items":[]}}"#.utf8) }
        return Data("""
            {"jsonrpc":"2.0","result":{"items":[{"issues":["single_disk","missing_live_video"],
            "copies":[{"filename":"IMG.jpg","location":"Exact","role":"primary","state":"indexed"}]}]}}
            """.replacingOccurrences(of: "\n", with: "").utf8)
    }
}

@Suite("只读相簿备份核查")
struct BackupAuditTests {
    private func sample(_ id: String, online: Bool = true) -> AssetSummary {
        AssetSummary(
            assetId: id, originLibraryId: "local-library", mediaKind: .livePhoto,
            primaryFilename: "IMG.jpg", capturedAt: nil, importedAt: "2026-10-10",
            width: nil, height: nil, durationMs: nil, locationLabel: nil, cameraMake: nil,
            cameraModel: nil, thumbRelPath: nil, isFavorite: false, rating: 0, isOnline: online,
            hashState: .verified, aiProvenanceKind: .unknown
        )
    }

    @Test("同名不同目录绝不猜测，本地离线和无法匹配的项目保留原顺序")
    func local() async throws {
        let client = UnixSocketRPCBackend(transport: BackupTransport(local: true, truncated: false))
        let result = try await client.backupAudit(
            libraryID: "actual-library",
            assets: [sample("unknown"), sample("known"), sample("offline", online: false)],
            localPaths: ["known": "/test/Exact/IMG.jpg"]
        )
        #expect(result.map(\.issues) == [[.unverified], [.singleDisk, .missingLiveVideo], [.offline]])
        #expect(result[1].copies.first?.state == .indexed)
    }

    @Test("历史路径能定位其他副本，但不能清除本地离线状态")
    func localOfflinePath() async throws {
        let client = UnixSocketRPCBackend(transport: BackupTransport(local: true, truncated: false))
        let result = try await client.backupAudit(
            libraryID: "actual-library", assets: [sample("offline", online: false)],
            localPaths: ["offline": "/test/Exact/IMG.jpg"]
        )
        #expect(result.first?.issues == [.singleDisk, .missingLiveVideo, .offline])
    }

    @Test("后端相簿按 ID 查询；缺行时不允许展示为全通过")
    func rpc() async throws {
        let client = UnixSocketRPCBackend(transport: BackupTransport(local: false, truncated: false))
        let result = try await client.backupAudit(libraryID: "actual-library", assets: [sample("daemon-id")])
        #expect(result.first?.issues == [.singleDisk, .missingLiveVideo])

        let bad = UnixSocketRPCBackend(transport: BackupTransport(local: false, truncated: true))
        await #expect(throws: POTagsBackendError.self) {
            _ = try await bad.backupAudit(libraryID: "actual-library", assets: [sample("daemon-id")])
        }
    }
}
