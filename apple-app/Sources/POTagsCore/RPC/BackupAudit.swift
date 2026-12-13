import Foundation

public enum BackupIssue: String, Decodable, Sendable, Equatable {
    case singleDisk = "single_disk"
    case missingPrimary = "missing_primary"
    case missingLiveVideo = "missing_live_video"
    case missingRaw = "missing_raw"
    case offline, unverified
    case unknownDevice = "unknown_device"
    case hashConflict = "hash_conflict"
    case splitSet = "split_set"
}

public struct BackupFinding: Decodable, Sendable {
    public struct Copy: Decodable, Sendable {
        public enum State: String, Decodable, Sendable {
            case indexed, missing, offline, unverified
            case unknownDevice = "unknown_device"
        }

        public let location: String
        public let filename: String
        public let role: FileRole
        public let state: State
    }

    public let issues: [BackupIssue]
    public let copies: [Copy]
}

private struct AuditRequest: Encodable, Sendable {
    struct Item: Encodable, Sendable {
        let assetID: String?
        let primaryPath: String?
        let livePhoto: Bool

        enum CodingKeys: String, CodingKey {
            case assetID = "asset_id"
            case primaryPath = "primary_path"
            case livePhoto = "live_photo"
        }
    }

    let libraryID: String
    let items: [Item]

    enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case items
    }
}

private struct AuditResponse: Decodable, Sendable {
    let items: [BackupFinding]
}

public extension UnixSocketRPCBackend {
    /// The local album and daemon do not share IDs. In local mode, only send
    /// exact primary paths. Missing mappings retain their place as unknown.
    func backupAudit(
        libraryID: String,
        assets: [AssetSummary],
        localPaths: [String: String]? = nil
    ) async throws -> [BackupFinding] {
        guard assets.count <= 128 else {
            throw POTagsBackendError.invalidState("每批最多核查 128 项")
        }

        var requests = [AuditRequest.Item]()
        var offsets = [Int]()
        var findings = assets.map {
            BackupFinding(issues: [$0.isOnline ? .unverified : .offline], copies: [])
        }
        for (index, asset) in assets.enumerated() {
            let live = asset.mediaKind == .livePhoto
            if let localPaths {
                guard let path = localPaths[asset.assetId], path.hasPrefix("/") else { continue }
                requests.append(.init(assetID: nil, primaryPath: path, livePhoto: live))
            } else {
                requests.append(.init(assetID: asset.assetId, primaryPath: nil, livePhoto: live))
            }
            offsets.append(index)
        }
        guard !requests.isEmpty else { return findings }

        let response: AuditResponse = try await callRaw(
            methodName: "assets.backup_audit",
            params: AuditRequest(libraryID: libraryID, items: requests)
        )
        guard response.items.count == requests.count else {
            throw POTagsBackendError.decodingError("备份核查结果不完整，请重新核查")
        }
        for (index, finding) in zip(offsets, response.items) {
            // A historical path may identify other copies. Do not silently drop
            // the warning if the local catalog still considers its source offline.
            if localPaths != nil, !assets[index].isOnline, !finding.issues.contains(.offline) {
                findings[index] = BackupFinding(issues: finding.issues + [.offline], copies: finding.copies)
            } else {
                findings[index] = finding
            }
        }
        return findings
    }
}

public extension LocalInteractiveBackend {
    /// These historical paths are lookup keys only, not proof of availability.
    func backupAuditPaths(for assetIDs: [String]) -> [String: String] {
        var paths: [String: String] = [:]
        for id in assetIDs where assetsById[id] != nil && !vaultedAssetIds.contains(id) {
            paths[id] = assetFileURLById[id]
        }
        return paths
    }
}
