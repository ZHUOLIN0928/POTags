import POTagsCore

struct BackupAuditReport {
    struct Row: Identifiable {
        let id: String
        let filename: String
        let finding: BackupFinding
    }

    var checked = 0
    var rows = [Row]()
}

@MainActor
extension AppStore {
    func auditAlbum(_ albumID: String, progress: (Int) -> Void) async throws -> BackupAuditReport {
        guard let libraryID = libraryToolsID else {
            throw POTagsBackendError.invalidState("连接资源库后才能核查备份")
        }
        let mode = dataSourceMode
        let client = activeClient
        let daemon = rpcBackend
        let sourceID = activeLibraryId
        let changed = POTagsBackendError.invalidState("相簿或资源库已变化，请重新核查")
        var report = BackupAuditReport()
        var seen = Set<String>()
        var total: Int?
        var cursor: String?
        repeat {
            try Task.checkCancellation()
            let page = try await client.assetsList(
                AssetsListParams(libraryId: sourceID, albumId: albumID, cursor: cursor, limit: 1000)
            )
            guard total == nil || total == page.totalCount else { throw changed }
            total = page.totalCount
            for start in stride(from: 0, to: page.items.count, by: 128) {
                try Task.checkCancellation()
                let assets = Array(page.items[start..<min(start + 128, page.items.count)])
                guard assets.allSatisfy({ seen.insert($0.assetId).inserted }) else { throw changed }
                var localPaths: [String: String]?
                if mode == .localFolder {
                    localPaths = await localBackend.backupAuditPaths(for: assets.map(\.assetId))
                }
                guard libraryToolsID == libraryID, sourceID == activeLibraryId,
                      mode == dataSourceMode, daemon === rpcBackend else { throw changed }
                let findings = try await daemon.backupAudit(
                    libraryID: libraryID, assets: assets, localPaths: localPaths
                )
                try Task.checkCancellation()
                for (asset, finding) in zip(assets, findings) where !finding.issues.isEmpty {
                    report.rows.append(.init(id: asset.assetId, filename: asset.primaryFilename, finding: finding))
                }
                report.checked += assets.count
                progress(report.checked)
            }
            if page.nextCursor != nil && (page.items.isEmpty || page.nextCursor == cursor) { throw changed }
            cursor = page.nextCursor
        } while cursor != nil
        guard report.checked == total, libraryToolsID == libraryID, sourceID == activeLibraryId,
              mode == dataSourceMode, daemon === rpcBackend else { throw changed }
        return report
    }
}
