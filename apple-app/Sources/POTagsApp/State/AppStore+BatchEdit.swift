import Foundation
import POTagsCore

@MainActor
extension AppStore {
    func editManualBatch(_ ids: [String], action: ManualBatchAction) async {
        guard let library = libraryToolsID, !ids.isEmpty else {
            showToast("请先连接本地引擎", isError: true)
            return
        }
        do {
            let targets: ManualBatchTargets
            if dataSourceMode == .localFolder {
                let paths = try ids.map { id in
                    guard let path = allFilePathMap[id] ?? localFilePathMap[id] else {
                        throw POTagsBackendError.invalidState("未能定位所有原片，请刷新图库后重试")
                    }
                    return POTagsDaemonPaths.standardizeFile(path)
                }
                targets = .paths(paths)
            } else {
                targets = .assetIds(ids)
            }
            let result = try await rpcBackend.editBatch(libraryId: library, targets: targets, action: action)
            guard libraryToolsID == library else { return }
            guard !result.changes.isEmpty else {
                showToast("所选项目没有变化")
                return
            }
            await reflectManualBatch(result, reversing: false)
            guard libraryToolsID == library else { return }
            showToast("已修改 \(result.changes.count) 项，可在「撤销批量整理」中恢复")
        } catch {
            showToast("无法确认批量修改：\(error.localizedDescription)", isError: true)
        }
    }

    func loadBatchHistory(library: String) async throws -> [ManualBatchPreview] {
        guard libraryToolsID == library else { throw POTagsBackendError.invalidState("请重新连接资源库") }
        return try await rpcBackend.previewBatchUndo(libraryId: library)
    }

    func undoManualBatch(_ preview: ManualBatchPreview, library: String) async throws {
        guard libraryToolsID == library else { throw POTagsBackendError.invalidState("当前资源库已切换") }
        let result = try await rpcBackend.undoBatch(libraryId: library, batchId: preview.id)
        guard libraryToolsID == library else { return }
        await reflectManualBatch(result, reversing: true)
        let skipped = result.skipped > 0 ? "，跳过 \(result.skipped) 项后续修改" : ""
        showToast("已恢复 \(result.changes.count) 项\(skipped)")
    }

    func patchLocalRating(assetId: String, value: Int) {
        if let idx = assetIndexById[assetId], idx < assets.count {
            assets[idx].rating = value
        }
        if let idx = cachedAllAssetIndexById[assetId], idx < cachedAllAssets.count {
            cachedAllAssets[idx].rating = value
        }
        if let detail = selectionState.validDetail(for: assetId) {
            var updated = detail.asset
            updated.rating = value
            selectionState.selectedAssetDetail = AssetsDetailResult(
                asset: updated, files: detail.files, signals: detail.signals
            )
        }
    }

    func cacheCurrentRating(assetId: String) async {
        guard let path = allFilePathMap[assetId] ?? localFilePathMap[assetId] else { return }
        let directory = activeLibraryDbDir
        let keys = await analysisCache.batchResolveFileKeys(for: [path])
        guard activeLibraryDbDir == directory, let idx = cachedAllAssetIndexById[assetId],
              idx < cachedAllAssets.count else { return }
        await analysisCache.storeManualEdits(
            directory: directory, ratings: [keys[path] ?? path: cachedAllAssets[idx].rating], records: [:]
        )
    }

    private func reflectManualBatch(_ result: ManualBatchResult, reversing: Bool) async {
        let library = activeLibraryId
        let directory = activeLibraryDbDir
        var local: [String: ManualBatchChange] = [:]
        for change in result.changes {
            daemonBridge.daemonDetailCache.removeValue(forKey: change.assetId)
            for path in change.paths {
                let standard = POTagsDaemonPaths.standardizeFile(path)
                if let id = assetIdByStandardizedPath[standard] {
                    local[id] = change
                }
            }
        }
        if let tag = result.tag {
            if reversing {
                for (key, matches) in daemonBridge.suggestedMatchesByAssetId {
                    daemonBridge.suggestedMatchesByAssetId[key] = matches.filter { $0.tag != tag }
                }
            } else if let prototype = result.prototype {
                let suggestions = parseSuggestedMatches(from: .object(["prototypes": .array([prototype])]))
                if let id = selectionState.primarySelectedAssetId {
                    daemonBridge.suggestedMatchesByAssetId[id] = suggestions
                }
            }
        }
        if dataSourceMode == .localFolder {
            let updated = await localBackend.mirrorManualBatch(
                local, libraryId: library, tag: result.tag, reversing: reversing
            )
            guard activeLibraryId == library, activeLibraryDbDir == directory else { return }
            var pathById: [String: String] = [:]
            for (id, asset) in updated {
                pathById[id] = allFilePathMap[id] ?? localFilePathMap[id]
                if result.tag == nil {
                    patchLocalRating(assetId: id, value: asset.rating)
                } else if let signal = asset.signals?.first(where: { $0.extractorName == "user_tags" }) {
                    patchLocalUserTagsSignal(assetId: id, signal: signal)
                }
            }
            let keys = await analysisCache.batchResolveFileKeys(for: Array(pathById.values))
            guard activeLibraryId == library, activeLibraryDbDir == directory else { return }
            var ratings: [String: Int] = [:]
            var records: [String: CachedUserTagRecord] = [:]
            for (id, path) in pathById {
                guard let index = cachedAllAssetIndexById[id], index < cachedAllAssets.count else { continue }
                let current = cachedAllAssets[index]
                let key = keys[path] ?? path
                if result.tag == nil {
                    ratings[key] = current.rating
                } else if let signal = current.signals?.first(where: { $0.extractorName == "user_tags" }) {
                    let obj = signal.payloadJson?.objectValue
                    records[key] = CachedUserTagRecord(
                        tags: obj?["tags"]?.arrayValue?.compactMap(\.stringValue) ?? [],
                        rejectedTags: obj?["rejected_tags"]?.arrayValue?.compactMap(\.stringValue) ?? [],
                        note: obj?["note"]?.stringValue ?? ""
                    )
                }
            }
            await analysisCache.storeManualEdits(directory: directory, ratings: ratings, records: records)
        }
        guard activeLibraryId == library, activeLibraryDbDir == directory else { return }
        await refreshAssets()
        triggerSelectedAssetDetailRefresh()
    }
}
