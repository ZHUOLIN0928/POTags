import Foundation
import POTagsCore

/// 统一权威人物引擎桥接（当 `potagsd` + 人脸 ONNX 就绪时以真 YuNet+SFace 与负反馈模型为唯一事实源）
/// 以及离线回退的负样本权重持久化与优雅退出任务收口。
@MainActor
public extension AppStore {
    /// 当后端已连接且 YuNet+SFace 人脸模型包就绪时，优先以 `potagsd` 作为人物聚类与负反馈唯一权威源。
    var shouldUseDaemonPeopleAuthority: Bool {
        guard rpcConnected else { return false }
        if dataSourceMode == .unixSocketRPC { return true }
        return daemonBridge.daemonLibraryId != nil && modelDownloads.inventory.facesReady
    }

    var effectiveDaemonLibraryId: String? {
        dataSourceMode == .unixSocketRPC ? activeLibraryId : daemonBridge.daemonLibraryId
    }

    /// 将 `potagsd` 权威人物列表同步到前端人物页（补齐 `coverFaceRect` 居中头像裁剪，并在本地模式下映射到可读本地路径）。
    @discardableResult
    func syncDaemonPeopleToWorkspace() async -> Bool {
        guard shouldUseDaemonPeopleAuthority, let libId = effectiveDaemonLibraryId else {
            return false
        }
        guard let peopleRes = try? await rpcBackend.peopleList(
            PeopleListParams(libraryId: libId, includeHidden: false)
        ) else {
            return false
        }

        if dataSourceMode == .unixSocketRPC {
            let mapped: [PersonCluster] = peopleRes.people.map { p in
                PersonCluster(
                    personId: p.personId,
                    name: p.name,
                    coverAssetId: p.coverAssetId,
                    coverFaceRect: p.coverFaceRect,
                    assetIds: [p.coverAssetId],
                    isFavorite: p.isFavorite,
                    reportedAssetCount: p.assetCount
                )
            }
            if people != mapped { people = mapped }
            if hiddenPeopleCount != peopleRes.hiddenCount { hiddenPeopleCount = peopleRes.hiddenCount }
            return !mapped.isEmpty
        }

        // `.localFolder` 模式下把后端封面资产映射回本地 assetId，保证缩略图和路径 100% 复用本地高速缓存
        var localByFilename: [String: [AssetSummary]] = [:]
        for asset in cachedAllAssets {
            localByFilename[asset.primaryFilename.lowercased(), default: []].append(asset)
        }
        var mapped: [PersonCluster] = []
        mapped.reserveCapacity(peopleRes.people.count)
        for p in peopleRes.people {
            var resolvedCoverId = p.coverAssetId
            if let localId = await resolveLocalAssetId(forDaemonAssetId: p.coverAssetId, localByFilename: localByFilename) {
                resolvedCoverId = localId
            }
            mapped.append(
                PersonCluster(
                    personId: p.personId,
                    name: p.name,
                    coverAssetId: resolvedCoverId,
                    coverFaceRect: p.coverFaceRect,
                    assetIds: [resolvedCoverId],
                    isFavorite: p.isFavorite,
                    reportedAssetCount: p.assetCount
                )
            )
        }
        if !mapped.isEmpty {
            if people != mapped { people = mapped }
            if hiddenPeopleCount != peopleRes.hiddenCount { hiddenPeopleCount = peopleRes.hiddenCount }
            return true
        }
        return false
    }

    func fetchUnifiedPersonAssets(personId: String) async -> [AssetSummary] {
        if personId.hasPrefix("person-"), rpcConnected, let libId = effectiveDaemonLibraryId {
            guard let res = try? await rpcBackend.peopleAssets(
                PeopleAssetsParams(libraryId: libId, personId: personId, limit: 1000)
            ) else {
                return []
            }
            if dataSourceMode == .unixSocketRPC {
                return res.items
            }
            var localByFilename: [String: [AssetSummary]] = [:]
            for asset in cachedAllAssets {
                localByFilename[asset.primaryFilename.lowercased(), default: []].append(asset)
            }
            var mapped: [AssetSummary] = []
            for rpcItem in res.items {
                if let localAsset = await resolveLocalAsset(forDaemonItem: rpcItem, localByFilename: localByFilename) {
                    mapped.append(localAsset)
                }
            }
            return mapped
        }
        return await localBackend.assetsForPerson(personId: personId)
    }

    /// 单次原子批量移出错误人物：后端一次性写入负原型、重算 Rocchio 质心/自适应阈值、将相似错脸归拢，并返回疑似残留错脸提醒。
    func performBatchUnassignFromPerson(_ assetIds: [String], personId: String) async {
        guard !assetIds.isEmpty else { return }
        let personName = people.first(where: { $0.personId == personId })?.name ?? "该人物"

        if personId.hasPrefix("person-"), rpcConnected, let libId = effectiveDaemonLibraryId {
            var items: [PeopleBatchUnassignItem] = []
            items.reserveCapacity(assetIds.count)
            for aid in assetIds {
                let targetAssetId: String
                if dataSourceMode == .unixSocketRPC {
                    targetAssetId = aid
                } else if let idx = cachedAllAssetIndexById[aid], idx < cachedAllAssets.count,
                          let remote = await resolveDaemonAssetId(for: cachedAllAssets[idx], libraryId: libId) {
                    targetAssetId = remote
                } else {
                    targetAssetId = aid
                }
                items.append(PeopleBatchUnassignItem(assetId: targetAssetId, faceOrdinal: nil))
            }
            do {
                let res = try await rpcBackend.peopleUpdate(
                    PeopleUpdateParams(personId: personId, action: "batch_unassign", libraryId: libId, items: items)
                )
                selectionState.exitMultiSelect()
                await refreshAlbumsAndRoots()
                let remaining = people.first(where: { $0.personId == personId })?.photoCount ?? 0
                if case .person(let activeId) = selection, activeId == personId {
                    if remaining == 0 {
                        selectDestination(.people)
                    } else {
                        await refreshAssets()
                    }
                }
                if showInspector { triggerSelectedAssetDetailRefresh() }
                let suspects = res.objectValue?["suspect_asset_ids"]?.arrayValue?.count ?? 0
                if suspects > 0 {
                    showToast("已移出 \(assetIds.count) 项并更新负样本权重；另有 \(suspects) 张高相似疑似错脸可复查")
                } else {
                    showToast("已将 \(assetIds.count) 项移出「\(personName)」并更新负样本排斥权重")
                }
                return
            } catch {
                showToast("移出人物失败：\(error.localizedDescription)", isError: true)
                return
            }
        }

        // 离线兜底模式：记录全量负样本对并即时重算离线聚类，避免移出后重聚类又弹回
        if let person = people.first(where: { $0.personId == personId }) {
            let remainingPeers = Set(person.assetIds).subtracting(assetIds)
            for removedId in assetIds {
                for peer in remainingPeers {
                    let key = removedId < peer ? "\(removedId)|\(peer)" : "\(peer)|\(removedId)"
                    rejectedFaceAssetPairs.insert(key)
                }
            }
        }
        for aid in assetIds {
            _ = await localBackend.removeAssetFromPerson(assetId: aid, personId: personId)
        }
        learnedFaceMergeGroups = learnedFaceMergeGroups.compactMap { group in
            let updated = group.subtracting(assetIds)
            return updated.count >= 2 ? updated : nil
        }
        selectionState.exitMultiSelect()
        await refreshAlbumsAndRoots()
        let remainingCount = people.first(where: { $0.personId == personId })?.photoCount ?? 0
        if case .person(let activeId) = selection, activeId == personId {
            if remainingCount == 0 {
                selectDestination(.people)
            } else {
                await refreshAssets()
            }
        }
        if showInspector { triggerSelectedAssetDetailRefresh() }
        showToast("已将 \(assetIds.count) 项移出「\(personName)」并更新负样本排斥权重")
    }

    private func resolveLocalAssetId(
        forDaemonAssetId daemonAssetId: String,
        localByFilename: [String: [AssetSummary]]
    ) async -> String? {
        if let cachedPath = daemonBridge.daemonAbsPathByAssetId[daemonAssetId] {
            let std = URL(fileURLWithPath: cachedPath).standardizedFileURL.path
            if let localId = assetIdByStandardizedPath[std] { return localId }
        }
        if let detail = try? await rpcBackend.assetsDetail(AssetsDetailParams(assetId: daemonAssetId)) {
            recordDaemonDetailPaths(detail)
            if let path = detail.files.first(where: { $0.role == .primary })?.absPath ?? detail.files.first?.absPath {
                let std = URL(fileURLWithPath: path).standardizedFileURL.path
                if let localId = assetIdByStandardizedPath[std] { return localId }
            }
            if let matches = localByFilename[detail.asset.primaryFilename.lowercased()], matches.count == 1 {
                return matches[0].assetId
            }
        }
        return nil
    }

    /// 完全退出前统一收口全部前端后台任务，确保断点落盘后再安全停机。
    func cancelBackgroundWorkersForShutdown() {
        placesState.resetForLibrarySwitch()
        autoOCRTask?.cancel()
        autoOCRTask = nil
        faceDetectTask?.cancel()
        faceDetectTask = nil
        qualityDedupTask?.cancel()
        qualityDedupTask = nil
        thumbPrewarmTask?.cancel()
        thumbPrewarmTask = nil
        jobTickerTask?.cancel()
        jobTickerTask = nil
        scanTask?.cancel()
        scanTask = nil
        deepSearchTask?.cancel()
        deepSearchTask = nil
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        refreshAssetsTask?.cancel()
        refreshAssetsTask = nil
        detailRefreshTask?.cancel()
        detailRefreshTask = nil
        daemonStartTask?.cancel()
        daemonStartTask = nil
    }
}
