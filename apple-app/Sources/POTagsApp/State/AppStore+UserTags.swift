import Foundation
import SwiftUI
import POTagsCore

/// 个人概念自学习标签、一键否决纠错、可检索备注与重复照片批量选择动作扩展（直连后端 `d303c95` `user_tags` 协议）
@MainActor
public extension AppStore {
    /// 启动时从外置盘持久化缓存批量恢复用户手动标签与备注
    func restorePersistedUserTags() async {
        guard dataSourceMode != .unixSocketRPC, !cachedAllAssets.isEmpty else { return }
        await analysisCache.configure(directoryPath: activeLibraryDbDir)
        let paths = cachedAllAssets.compactMap { allFilePathMap[$0.assetId] }
        let fileKeysByPath = await analysisCache.batchResolveFileKeys(for: paths)
        let pairs: [(assetId: String, fileKey: String)] = cachedAllAssets.compactMap { asset in
            guard let path = allFilePathMap[asset.assetId] else { return nil }
            return (asset.assetId, fileKeysByPath[path] ?? path)
        }
        let library = activeLibraryId
        let ratings = await analysisCache.batchRatings(for: pairs)
        guard activeLibraryId == library else { return }
        await localBackend.restoreCachedRatings(ratings, libraryId: library)
        guard activeLibraryId == library else { return }
        for (id, rating) in ratings { patchLocalRating(assetId: id, value: rating) }
        let records = await analysisCache.batchUserTagRecords(for: pairs)
        guard !records.isEmpty else { return }
        let restoredSignals = await localBackend.applyBatchUserTagRecords(records)
        for (aid, sig) in restoredSignals {
            patchLocalUserTagsSignal(assetId: aid, signal: sig)
        }
    }

    func addUserTag(_ rawTag: String, for asset: AssetSummary) async {
        let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty else { return }
        let payload: JSONValue = .object([
            "action": .string("add"),
            "tags": .array([.string(tag)])
        ])
        let suggestions = await performUserTagMutation(asset: asset, payload: payload)
        if !suggestions.isEmpty {
            showToast("已添加「\(tag)」· 发现 \(suggestions.count) 张视觉相似照片")
        } else {
            showToast("已添加标签「\(tag)」")
        }
    }

    func removeUserTag(_ tag: String, for asset: AssetSummary) async {
        let payload: JSONValue = .object([
            "action": .string("remove"),
            "tags": .array([.string(tag)])
        ])
        _ = await performUserTagMutation(asset: asset, payload: payload)
        showToast("已移除标签「\(tag)」")
    }

    func rejectTag(_ tag: String, for asset: AssetSummary) async {
        let payload: JSONValue = .object([
            "action": .string("reject"),
            "tags": .array([.string(tag)])
        ])
        _ = await performUserTagMutation(asset: asset, payload: payload)
        // 从当前推荐列表移除该否决项
        if var existing = daemonBridge.suggestedMatchesByAssetId[asset.assetId] {
            existing.removeAll { $0.tag == tag }
            daemonBridge.suggestedMatchesByAssetId[asset.assetId] = existing
        }
        showToast("已纠错否决「\(tag)」并更新个人模型")
    }

    func saveUserNote(_ rawNote: String, for asset: AssetSummary) async {
        let trimmed = rawNote.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload: JSONValue = .object([
            "action": .string("set_note"),
            "note": .string(trimmed)
        ])
        _ = await performUserTagMutation(asset: asset, payload: payload)
        showToast(trimmed.isEmpty ? "已清空照片备注" : "已保存备注并更新搜索索引")
    }

    func acceptSuggestedMatch(_ match: SuggestedConceptMatch, sourceAssetId: String) async {
        guard let targetLocalId = match.localAssetId,
              let targetAsset = assetSummary(for: targetLocalId) else {
            showToast("未在当前图库定位到该推荐照片", isError: true)
            return
        }
        await addUserTag(match.tag, for: targetAsset)
        if var existing = daemonBridge.suggestedMatchesByAssetId[sourceAssetId] {
            existing.removeAll { $0.id == match.id }
            daemonBridge.suggestedMatchesByAssetId[sourceAssetId] = existing
        }
    }

    func rejectSuggestedMatch(_ match: SuggestedConceptMatch, sourceAssetId: String) async {
        if let targetLocalId = match.localAssetId,
           let targetAsset = assetSummary(for: targetLocalId) {
            await rejectTag(match.tag, for: targetAsset)
        }
        if var existing = daemonBridge.suggestedMatchesByAssetId[sourceAssetId] {
            existing.removeAll { $0.id == match.id }
            daemonBridge.suggestedMatchesByAssetId[sourceAssetId] = existing
        }
    }

    /// 快捷触发按某标签搜索全库（点击检视器内的标签胶囊即可秒搜）
    func searchByTag(_ tag: String) {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        closeLightbox()
        searchHighlightState.scope = .all
        searchText = trimmed
        triggerAssetsRefresh()
    }

    /// 批量给多选照片贴上同一个个人概念标签（一次驱动多样本 SigLIP2 个人原型学习与相似召回）
    func batchAddUserTag(_ rawTag: String, to assetIds: [String]) async {
        let tag = rawTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty, !assetIds.isEmpty else { return }
        if libraryToolsID != nil {
            await editManualBatch(assetIds, action: .addTag(tag))
            return
        }
        // Offline/fixture libraries keep their existing local tag editor; no daemon history is claimed.
        let payload: JSONValue = .object([
            "action": .string("add"),
            "tags": .array([.string(tag)])
        ])
        var applied = 0
        var latestSuggestionsCount = 0
        for id in assetIds {
            guard let asset = assetSummary(for: id) else { continue }
            let suggestions = await performUserTagMutation(asset: asset, payload: payload)
            applied += 1
            if !suggestions.isEmpty { latestSuggestionsCount = suggestions.count }
        }
        guard applied > 0 else { return }
        if latestSuggestionsCount > 0 {
            showToast("已为 \(applied) 项贴上「\(tag)」· 发现 \(latestSuggestionsCount) 张相似照片")
        } else {
            showToast("已为 \(applied) 项贴上标签「\(tag)」")
        }
    }

    /// 批量收藏多选照片
    func batchFavoriteAssets(_ assetIds: [String]) async {
        guard dataSourceMode != .unixSocketRPC, !assetIds.isEmpty else { return }
        var changed = 0
        for id in assetIds {
            guard let asset = assetSummary(for: id), !asset.isFavorite else { continue }
            await toggleFavorite(assetId: id)
            changed += 1
        }
        if changed > 0 {
            showToast("已收藏 \(changed) 项照片")
        } else {
            showToast("所选照片已在个人收藏中")
        }
    }

    /// 重复照片分组一键勾选非推荐副本（进入多选态，零删除原图，方便用户复核后批量导出/整理）
    func selectNonRecommendedDuplicates(ids: [String], replaceExisting: Bool = false) {
        guard selection == .album("smart-duplicates") else { return }
        // Users can rate or favorite a photo after the group was cached.
        let ids = ids.filter { id in
            guard let index = assetIndexById[id], assets.indices.contains(index) else { return false }
            let asset = assets[index]
            return asset.assetId == id && asset.isOnline && !asset.isFavorite && asset.rating == 0
        }
        guard !ids.isEmpty else { return }
        selectionState.isMultiSelectMode = true
        if replaceExisting {
            selectionState.selectedAssetIds = Set(ids)
        } else {
            selectionState.selectedAssetIds.formUnion(ids)
        }
        if let first = ids.first {
            selectionState.primarySelectedAssetId = first
            selectionState.anchorAssetId = first
        }
        showToast("已勾选 \(ids.count) 张待复核照片，请对比后再整理")
    }

    // MARK: - Internal Dual-Write (Local + External Disk Cache + Rust potagsd Prototype Sync)

    private func assetSummary(for assetId: String) -> AssetSummary? {
        if let idx = assetIndexById[assetId], idx < assets.count {
            return assets[idx]
        }
        if let cIdx = cachedAllAssetIndexById[assetId], cIdx < cachedAllAssets.count {
            return cachedAllAssets[cIdx]
        }
        return nil
    }

    @discardableResult
    private func performUserTagMutation(asset: AssetSummary, payload: JSONValue) async -> [SuggestedConceptMatch] {
        var collectedSuggestions: [SuggestedConceptMatch] = []

        if dataSourceMode == .unixSocketRPC {
            if let res = try? await activeClient.assetsUpsertSignal(
                AssetsUpsertSignalParams(
                    assetId: asset.assetId,
                    signalType: "exif_extended",
                    extractorName: "user_tags",
                    extractorVersion: "1",
                    payloadJson: payload
                )
            ) {
                collectedSuggestions = parseSuggestedMatches(from: res.userTags)
            }
            triggerSelectedAssetDetailRefresh()
            if !collectedSuggestions.isEmpty {
                daemonBridge.suggestedMatchesByAssetId[asset.assetId] = collectedSuggestions
            }
            return collectedSuggestions
        }

        // 1. 写入本地状态机并更新内存资产信号与缓存
        _ = try? await localBackend.assetsUpsertSignal(
            AssetsUpsertSignalParams(
                assetId: asset.assetId,
                signalType: "exif_extended",
                extractorName: "user_tags",
                extractorVersion: "1",
                payloadJson: payload
            )
        )
        if let updatedDetail = try? await localBackend.assetsDetail(AssetsDetailParams(assetId: asset.assetId)) {
            if let userSig = updatedDetail.signals.first(where: { $0.extractorName == "user_tags" }) {
                patchLocalUserTagsSignal(assetId: asset.assetId, signal: userSig)
                await persistUserTagSignalToDisk(assetId: asset.assetId, signal: userSig)
            }
            if let existing = selectionState.validDetail(for: asset.assetId) {
                let merged = mergeUpdatedUserTags(into: existing, from: updatedDetail.signals)
                selectionState.selectedAssetDetail = merged
            } else if selectionState.primarySelectedAssetId == asset.assetId {
                selectionState.selectedAssetDetail = updatedDetail
            }
        }

        // 2. 若本地 Rust `potagsd` 已连接，按标准化 `abs_path` 同步透传以驱动真实 SigLIP2 个人概念原型学习
        if rpcConnected, let libId = daemonBridge.daemonLibraryId,
           let daemonAssetId = await resolveDaemonAssetId(for: asset, libraryId: libId) {
            if let rpcRes = try? await rpcBackend.assetsUpsertSignal(
                AssetsUpsertSignalParams(
                    assetId: daemonAssetId,
                    signalType: "exif_extended",
                    extractorName: "user_tags",
                    extractorVersion: "1",
                    payloadJson: payload
                )
            ) {
                daemonBridge.daemonDetailCache.removeValue(forKey: daemonAssetId)
                collectedSuggestions = parseSuggestedMatches(from: rpcRes.userTags)
                if !collectedSuggestions.isEmpty {
                    daemonBridge.suggestedMatchesByAssetId[asset.assetId] = collectedSuggestions
                }
            }
        }

        if showInspector {
            triggerSelectedAssetDetailRefresh()
        }
        return collectedSuggestions
    }

    internal func parseSuggestedMatches(from userTagsResult: JSONValue?) -> [SuggestedConceptMatch] {
        guard let prototypes = userTagsResult?.objectValue?["prototypes"]?.arrayValue else { return [] }
        let localByFilename: [String: String] = Dictionary(
            cachedAllAssets.map { ($0.primaryFilename.lowercased(), $0.assetId) },
            uniquingKeysWith: { first, _ in first }
        )

        var matches: [SuggestedConceptMatch] = []
        for proto in prototypes {
            guard let obj = proto.objectValue,
                  let tag = obj["tag"]?.stringValue,
                  let suggested = obj["suggested_matches"]?.arrayValue else { continue }
            for entry in suggested {
                guard let mObj = entry.objectValue,
                      let dId = mObj["asset_id"]?.stringValue,
                      let fname = mObj["primary_filename"]?.stringValue else { continue }
                let sim: Double = {
                    if case .number(let n) = mObj["similarity"] { return n }
                    return 0.75
                }()
                let localId: String? = {
                    if dataSourceMode == .unixSocketRPC { return dId }
                    if let knownPath = daemonBridge.daemonAbsPathByAssetId[dId],
                       let byPath = assetIdByStandardizedPath[knownPath] {
                        return byPath
                    }
                    return localByFilename[fname.lowercased()]
                }()
                matches.append(
                    SuggestedConceptMatch(
                        tag: tag,
                        daemonAssetId: dId,
                        localAssetId: localId,
                        primaryFilename: fname,
                        similarity: sim
                    )
                )
            }
        }
        return matches
    }

    internal func patchLocalUserTagsSignal(assetId: String, signal: AssetSignal) {
        if let idx = assetIndexById[assetId], idx < assets.count {
            var sigs = assets[idx].signals ?? []
            sigs.removeAll { $0.extractorName == "user_tags" }
            sigs.append(signal)
            assets[idx].signals = sigs
        }
        if let cIdx = cachedAllAssetIndexById[assetId], cIdx < cachedAllAssets.count {
            var sigs = cachedAllAssets[cIdx].signals ?? []
            sigs.removeAll { $0.extractorName == "user_tags" }
            sigs.append(signal)
            cachedAllAssets[cIdx].signals = sigs
        }
    }

    private func mergeUpdatedUserTags(into existing: AssetsDetailResult, from localSignals: [AssetSignal]) -> AssetsDetailResult {
        var sigs = existing.signals
        sigs.removeAll { $0.extractorName == "user_tags" }
        if let updated = localSignals.first(where: { $0.extractorName == "user_tags" }) {
            sigs.append(updated)
            let rejected = Set(updated.payloadJson?.objectValue?["rejected_tags"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            if !rejected.isEmpty {
                for idx in sigs.indices where sigs[idx].extractorName == "potags_auto_tags" {
                    if var autoObj = sigs[idx].payloadJson?.objectValue,
                       let arr = autoObj["tags"]?.arrayValue {
                        autoObj["tags"] = .array(arr.filter { item in
                            guard let t = item.objectValue?["tag"]?.stringValue else { return true }
                            return !rejected.contains(t)
                        })
                        sigs[idx] = AssetSignal(
                            signalId: sigs[idx].signalId,
                            signalType: sigs[idx].signalType,
                            extractorName: sigs[idx].extractorName,
                            extractorVersion: sigs[idx].extractorVersion,
                            confidence: sigs[idx].confidence,
                            textSummary: sigs[idx].textSummary,
                            payloadJson: .object(autoObj)
                        )
                    }
                }
            }
        }
        return AssetsDetailResult(asset: existing.asset, files: existing.files, signals: sigs)
    }

    private func persistUserTagSignalToDisk(assetId: String, signal: AssetSignal) async {
        guard let path = allFilePathMap[assetId] ?? localFilePathMap[assetId] else { return }
        let obj = signal.payloadJson?.objectValue
        let record = CachedUserTagRecord(
            tags: obj?["tags"]?.arrayValue?.compactMap(\.stringValue) ?? [],
            rejectedTags: obj?["rejected_tags"]?.arrayValue?.compactMap(\.stringValue) ?? [],
            note: obj?["note"]?.stringValue ?? ""
        )
        let keys = await analysisCache.batchResolveFileKeys(for: [path])
        let fileKey = keys[path] ?? path
        await analysisCache.setUserTagRecord(record, for: fileKey)
        await analysisCache.flush()
    }
}
