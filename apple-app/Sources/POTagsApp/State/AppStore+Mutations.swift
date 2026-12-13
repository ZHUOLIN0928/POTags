import Foundation
import SwiftUI
import AppKit
import POTagsCore

/// AppStore 数据源热切与资产/相簿/人物/目录变更操作扩展
@MainActor
public extension AppStore {
    // MARK: - Data Source Switching

    func switchToSampleFixtures() async {
        cancelBackgroundWorkers()
        ThumbnailCache.shared.cancelAllPrefetches()
        dataSourceMode = .goldenFixtures
        lightboxAssetId = nil
        selectionState.clear()
        jobsState.ocrCheckedEmptyAssetIds.removeAll()
        do {
            try await localBackend.loadGoldenFixtures()
            let meta = await localBackend.currentLibraryMetadata()
            activeLibraryId = meta.id
            activeLibraryName = "示例图库"
            selection = .allPhotos
            previousNonTaskDestination = .allPhotos
            gridFilter.reset()
            searchText = ""
            await refreshAll()
            ensureJobTickerRunning()
            showToast("已切换至示例图库")
        } catch {
            showToast("加载失败：\(error.localizedDescription)", isError: true)
        }
    }

    func switchToLocalFolder(paths: [String]) async {
        await startLibraryScanAndEnter(
            libraryName: activeLibraryName,
            dbDir: activeLibraryDbDir,
            rootPaths: paths
        )
    }

    func testAndSwitchToUnixSocketRPC(switchImmediately: Bool) async -> (Bool, String) {
        replaceRPCBackend(socketPath: rpcSocketPath)
        do {
            let ping = try await rpcBackend.systemPing()
            rpcConnected = true
            let msg = "已连接 · v\(ping.engineVersion)"
            rpcPingStatusMessage = msg
            if switchImmediately {
                cancelBackgroundWorkers()
                dataSourceMode = .unixSocketRPC
                lightboxAssetId = nil
                selection = .allPhotos
                selectionState.clear()
                await refreshAll()
                showToast("已连接本地引擎")
            }
            return (true, msg)
        } catch {
            rpcConnected = false
            let msg = "未检测到运行中的本地服务"
            rpcPingStatusMessage = msg
            if switchImmediately {
                dataSourceMode = .localFolder
            }
            return (false, msg)
        }
    }

    // MARK: - Asset, Album, People & Root Mutations

    func resolveLocalFilePath(for assetId: String) async -> String? {
        if let fast = localFilePathMap[assetId] ?? allFilePathMap[assetId] { return fast }
        if dataSourceMode == .unixSocketRPC {
            return await resolveRPCAssetFilePath(for: assetId)
        }
        return await localBackend.resolveLocalFilePath(for: assetId)
    }

    /// 将拖拽落入相簿的真实文件 URL 还原为资产 ID（O(1) 哈希反查）；若该资产属于当前多选集合，则自动携带全部已选项批量入簿
    func resolveAssetIdsForDroppedURLs(_ urls: [URL]) -> [String] {
        var matched: [String] = []
        var seen: Set<String> = []
        for url in urls {
            let targetPath = url.standardizedFileURL.path
            let aid = assetIdByStandardizedPath[targetPath]
                ?? assetIdByStandardizedPath[url.path]
                ?? allFilePathMap.first(where: { ($0.value as NSString).standardizingPath == targetPath })?.key
            if let aid {
                if selectionState.isSelected(aid), selectionState.selectionCount > 1 {
                    for sid in selectionState.selectedAssetIds where !seen.contains(sid) {
                        seen.insert(sid)
                        matched.append(sid)
                    }
                } else if !seen.contains(aid) {
                    seen.insert(aid)
                    matched.append(aid)
                }
            }
        }
        return matched
    }

    func resolveLiveVideoPath(for assetId: String) async -> String? {
        guard dataSourceMode != .unixSocketRPC else { return nil }
        return await localBackend.resolveLiveVideoPath(for: assetId)
    }

    func renamePerson(personId: String, newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if dataSourceMode == .unixSocketRPC {
            let person = people.first(where: { $0.personId == personId })
            guard let anchorAssetId = person?.coverAssetId ?? person?.assetIds.first else {
                showToast("未找到可标记的人物照片", isError: true)
                return
            }
            let willMerge = people.contains(where: { $0.personId != personId && $0.name == trimmed })
            let faceOrdinal = await resolveFaceOrdinal(for: anchorAssetId, personId: personId)
            do {
                _ = try await activeClient.assetsUpsertSignal(
                    AssetsUpsertSignalParams(
                        assetId: anchorAssetId,
                        signalType: "face_summary",
                        extractorName: "user_identity_label",
                        extractorVersion: "1",
                        textSummary: trimmed,
                        payloadJson: .object([
                            "action": .string("label"),
                            "face_ordinal": .number(Double(faceOrdinal)),
                            "display_name": .string(trimmed)
                        ])
                    )
                )
            } catch {
                showToast("重命名失败：\(error.localizedDescription)", isError: true)
                return
            }
            await refreshAlbumsAndRoots()
            if case .person(let activeId) = selection {
                if !people.contains(where: { $0.personId == activeId }) {
                    if let target = people.first(where: { $0.name == trimmed }) {
                        selectDestination(.person(target.personId))
                    } else {
                        selectDestination(.people)
                    }
                } else {
                    await refreshAssets()
                }
            }
            if showInspector { triggerSelectedAssetDetailRefresh() }
            showToast(willMerge ? "已合并至「\(trimmed)」" : "已重命名为「\(trimmed)」")
            return
        }

        let merged = await localBackend.renamePerson(personId: personId, newName: trimmed)
        await refreshAlbumsAndRoots()
        if case .person(let activeId) = selection, !people.contains(where: { $0.personId == activeId }) {
            if let target = people.first(where: { $0.name == trimmed }) {
                selectDestination(.person(target.personId))
            } else {
                selectDestination(.people)
            }
        }
        if showInspector { triggerSelectedAssetDetailRefresh() }
        showToast(merged ? "已合并至「\(trimmed)」" : "已重命名为「\(trimmed)」")
    }

    func mergePerson(sourceId: String, into targetId: String) async {
        guard sourceId != targetId else { return }
        let targetName = people.first(where: { $0.personId == targetId })?.name ?? "人物"

        if dataSourceMode == .unixSocketRPC {
            let sourcePerson = people.first(where: { $0.personId == sourceId })
            let targetPerson = people.first(where: { $0.personId == targetId })
            guard let anchorAssetId = sourcePerson?.coverAssetId
                ?? sourcePerson?.assetIds.first
                ?? targetPerson?.coverAssetId
                ?? targetPerson?.assetIds.first
                ?? assets.first?.assetId else {
                showToast("未找到可关联的人物照片", isError: true)
                return
            }
            do {
                _ = try await activeClient.assetsUpsertSignal(
                    AssetsUpsertSignalParams(
                        assetId: anchorAssetId,
                        signalType: "face_summary",
                        extractorName: "user_identity_label",
                        extractorVersion: "1",
                        textSummary: targetName,
                        payloadJson: .object([
                            "action": .string("merge_identities"),
                            "source_identity_id": .string(sourceId),
                            "target_identity_id": .string(targetId)
                        ])
                    )
                )
            } catch {
                showToast("合并人物失败：\(error.localizedDescription)", isError: true)
                return
            }
            await refreshAlbumsAndRoots()
            if case .person(let activeId) = selection {
                if activeId == sourceId {
                    selectDestination(.person(targetId))
                } else if activeId == targetId {
                    await refreshAssets()
                }
            }
            if showInspector { triggerSelectedAssetDetailRefresh() }
            showToast("已合并至「\(targetName)」并更新人物模型")
            return
        }

        let srcAssets = Set(people.first(where: { $0.personId == sourceId })?.assetIds ?? [])
        let dstAssets = Set(people.first(where: { $0.personId == targetId })?.assetIds ?? [])
        let combined = srcAssets.union(dstAssets)
        if !combined.isEmpty {
            if let existingIdx = learnedFaceMergeGroups.firstIndex(where: { !$0.isDisjoint(with: combined) }) {
                learnedFaceMergeGroups[existingIdx].formUnion(combined)
            } else {
                learnedFaceMergeGroups.append(combined)
            }
        }
        await localBackend.mergePeople(sourcePersonId: sourceId, targetPersonId: targetId)
        await refreshAlbumsAndRoots()
        if case .person(let activeId) = selection, activeId == sourceId {
            selectDestination(.person(targetId))
        }
        if showInspector { triggerSelectedAssetDetailRefresh() }
        showToast("已合并至「\(targetName)」并更新人物模型")
    }

    func unassignAssetFromPerson(assetId: String, personId: String) async {
        let personName = people.first(where: { $0.personId == personId })?.name ?? "人物"

        if dataSourceMode == .unixSocketRPC {
            let faceOrdinal = await resolveFaceOrdinal(for: assetId, personId: personId)
            do {
                _ = try await activeClient.assetsUpsertSignal(
                    AssetsUpsertSignalParams(
                        assetId: assetId,
                        signalType: "face_summary",
                        extractorName: "user_identity_label",
                        extractorVersion: "1",
                        payloadJson: .object([
                            "action": .string("unassign"),
                            "face_ordinal": .number(Double(faceOrdinal))
                        ])
                    )
                )
            } catch {
                showToast("移出人物失败：\(error.localizedDescription)", isError: true)
                return
            }
            await refreshAlbumsAndRoots()
            let remainingCount = people.first(where: { $0.personId == personId })?.assetIds.count ?? 0
            if case .person(let activeId) = selection, activeId == personId {
                if remainingCount == 0 {
                    selectDestination(.people)
                } else {
                    await refreshAssets()
                }
            }
            if showInspector { triggerSelectedAssetDetailRefresh() }
            showToast("已将该照片移出「\(personName)」")
            return
        }

        let removed = await localBackend.removeAssetFromPerson(assetId: assetId, personId: personId)
        guard removed else { return }
        learnedFaceMergeGroups = learnedFaceMergeGroups.compactMap { group in
            var updated = group
            updated.remove(assetId)
            return updated.count >= 2 ? updated : nil
        }
        await refreshAlbumsAndRoots()
        let remainingCount = people.first(where: { $0.personId == personId })?.assetIds.count ?? 0
        if case .person(let activeId) = selection, activeId == personId {
            if remainingCount == 0 {
                selectDestination(.people)
            } else {
                await refreshAssets()
            }
        }
        if showInspector { triggerSelectedAssetDetailRefresh() }
        showToast("已将该照片移出「\(personName)」")
    }

    private func resolveFaceOrdinal(for assetId: String, personId: String) async -> Int {
        func extractOrdinal(from signals: [AssetSignal]?) -> Int? {
            guard let signals else { return nil }
            for sig in signals where sig.signalType == "face_summary" {
                guard let faces = sig.payloadJson?.objectValue?["faces"]?.arrayValue else { continue }
                for (index, face) in faces.enumerated() {
                    guard let obj = face.objectValue,
                          obj["identity_id"]?.stringValue == personId else { continue }
                    if case .number(let n) = obj["ordinal"] {
                        return Int(n)
                    }
                    if case .number(let n) = obj["face_ordinal"] {
                        return Int(n)
                    }
                    return index
                }
            }
            return nil
        }

        if let idx = assetIndexById[assetId], idx < assets.count,
           let ordinal = extractOrdinal(from: assets[idx].signals) {
            return ordinal
        }
        if let cached = cachedAllAssets.first(where: { $0.assetId == assetId }),
           let ordinal = extractOrdinal(from: cached.signals) {
            return ordinal
        }
        if let detail = selectionState.validDetail(for: assetId),
           let ordinal = extractOrdinal(from: detail.signals) {
            return ordinal
        }
        if dataSourceMode == .unixSocketRPC,
           let detail = try? await activeClient.assetsDetail(AssetsDetailParams(assetId: assetId)),
           let ordinal = extractOrdinal(from: detail.signals) {
            return ordinal
        }
        return 0
    }

    var favoritePeople: [PersonCluster] {
        people.filter { $0.isFavorite }
    }

    func togglePersonFavorite(personId: String) async {
        if dataSourceMode == .unixSocketRPC {
            let currentlyFav = people.first(where: { $0.personId == personId })?.isFavorite ?? false
            let name = people.first(where: { $0.personId == personId })?.name ?? "人物"
            await performRPCPeopleUpdate(
                personId: personId,
                action: currentlyFav ? "unfavorite" : "favorite",
                toastMessage: currentlyFav ? "已取消收藏人物「\(name)」" : "已收藏人物「\(name)」"
            )
            return
        }
        var nowFav = false
        var personName = "人物"
        if let idx = people.firstIndex(where: { $0.personId == personId }) {
            people[idx].isFavorite.toggle()
            nowFav = people[idx].isFavorite
            personName = people[idx].name
            if let favIdx = smartAlbums.firstIndex(where: { $0.albumId == "smart-favorites" }) {
                smartAlbums[favIdx].assetCount = max(0, smartAlbums[favIdx].assetCount + (nowFav ? 1 : -1))
            }
        }
        _ = await localBackend.togglePersonFavorite(personId: personId)
        await refreshSmartAlbumsAndPeopleLight()
        showToast(nowFav ? "已收藏人物「\(personName)」" : "已取消收藏人物「\(personName)」")
    }

    func hidePerson(personId: String) async {
        let name = people.first(where: { $0.personId == personId })?.name ?? "人物"
        if dataSourceMode == .unixSocketRPC {
            await performRPCPeopleUpdate(personId: personId, action: "hide", toastMessage: "已隐藏「\(name)」")
            return
        }
        await localBackend.hidePerson(personId: personId)
        await refreshAlbumsAndRoots()
        if case .person(let activeId) = selection, activeId == personId {
            selectDestination(.people)
        }
        showToast("已隐藏「\(name)」")
    }

    func unhideAllPeople() async {
        if dataSourceMode == .unixSocketRPC {
            await performRPCPeopleUpdate(personId: nil, action: "unhide_all", toastMessage: "已恢复全部隐藏人物")
            return
        }
        await localBackend.unhideAllPeople()
        await refreshAlbumsAndRoots()
        showToast("已恢复全部隐藏人物")
    }

    func toggleRootOnline(rootId: String) async {
        guard dataSourceMode != .unixSocketRPC else { return }
        await localBackend.toggleRootOnline(rootId: rootId)
        await refreshAll()
        if let root = watchRoots.first(where: { $0.rootId == rootId }) {
            showToast("\(root.displayName) · \(root.isOnline ? "已连接" : "已离线")")
        }
    }

    func removeWatchRoot(rootId: String) async {
        guard let root = watchRoots.first(where: { $0.rootId == rootId }) else { return }
        _ = await unlinkWatchRootFromActiveLibrary(root: root)
    }

    func mountNewReadOnlyDirectory(path: String) async {
        do {
            let url = URL(fileURLWithPath: path)
            showToast("正在扫描并链接「\(url.lastPathComponent)」...")
            _ = try await activeClient.libraryMountRoot(
                LibraryMountRootParams(
                    libraryId: activeLibraryId,
                    absPath: path,
                    displayName: url.lastPathComponent,
                    autoIngestNew: true
                )
            )
            await refreshAll()
            if dataSourceMode == .localFolder {
                await syncMountedRootToDaemon(path: path)
                await resumeBackgroundWorkersAfterMount()
            }
            persistActiveLibrarySnapshotToRegistry()
            showSuccessToast("导入目录已完成 · 已添加「\(url.lastPathComponent)」")
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    func createUserAlbum(title: String, initialAssetIds: [String] = []) async {
        if dataSourceMode == .unixSocketRPC {
            await performRPCAlbumCreate(title: title, initialAssetIds: initialAssetIds)
            return
        }
        let album = await localBackend.createUserAlbum(title: title)
        if !initialAssetIds.isEmpty {
            await localBackend.addAssets(initialAssetIds, toAlbum: album.albumId)
        }
        await refreshAlbumsAndRoots()
        selectDestination(.album(album.albumId))
        if initialAssetIds.isEmpty {
            showToast("已创建相簿「\(album.title)」")
        } else {
            showToast("已创建「\(album.title)」并加入 \(initialAssetIds.count) 项")
        }
    }

    func renameUserAlbum(albumId: String, newTitle: String) async {
        if dataSourceMode == .unixSocketRPC {
            await performRPCAlbumRename(albumId: albumId, newTitle: newTitle)
            return
        }
        await localBackend.renameUserAlbum(albumId: albumId, newTitle: newTitle)
        await refreshAlbumsAndRoots()
        showToast("已重命名相簿为「\(newTitle)」")
    }

    func deleteUserAlbum(albumId: String) async {
        if dataSourceMode == .unixSocketRPC {
            await performRPCAlbumDelete(albumId: albumId)
            return
        }
        let name = userAlbums.first(where: { $0.albumId == albumId })?.title ?? "相簿"
        await localBackend.deleteUserAlbum(albumId: albumId)
        if selection == .album(albumId) {
            selectDestination(.allPhotos)
        }
        await refreshAlbumsAndRoots()
        showToast("已删除相簿「\(name)」")
    }

    func addAssets(_ assetIds: [String], toAlbum albumId: String) async {
        guard !assetIds.isEmpty else { return }
        if dataSourceMode == .unixSocketRPC {
            await performRPCAlbumAddAssets(assetIds, toAlbum: albumId)
            return
        }
        await localBackend.addAssets(assetIds, toAlbum: albumId)
        await refreshAlbumsAndRoots()
        if selection == .album(albumId) {
            await refreshAssets()
        }
        if let name = userAlbums.first(where: { $0.albumId == albumId })?.title {
            showToast("已将 \(assetIds.count) 项加入「\(name)」")
        }
    }

    func removeAssetsFromCurrentAlbum(_ assetIds: [String]) async {
        guard let albumId = activeUserAlbumId, !assetIds.isEmpty else { return }
        if dataSourceMode == .unixSocketRPC {
            await performRPCAlbumRemoveAssets(assetIds, fromAlbum: albumId)
            return
        }
        await localBackend.removeAssets(assetIds, fromAlbum: albumId)
        await refreshAlbumsAndRoots()
        await refreshAssets()
        showToast("已从当前相簿移出 \(assetIds.count) 项")
    }

    func toggleFavorite(assetId: String) async {
        var nowFav = false
        if let idx = assetIndexById[assetId], idx < assets.count {
            assets[idx].isFavorite.toggle()
            nowFav = assets[idx].isFavorite
            if idx < gridItems.count { gridItems[idx].isFavorite = nowFav }
            if let cIdx = cachedAllAssetIndexById[assetId], cIdx < cachedAllAssets.count {
                cachedAllAssets[cIdx].isFavorite = nowFav
            }
            if let favIdx = smartAlbums.firstIndex(where: { $0.albumId == "smart-favorites" }) {
                smartAlbums[favIdx].assetCount = max(0, smartAlbums[favIdx].assetCount + (nowFav ? 1 : -1))
            }
            if let detail = selectionState.validDetail(for: assetId) {
                var updated = detail.asset
                updated.isFavorite = nowFav
                selectionState.selectedAssetDetail = AssetsDetailResult(asset: updated, files: detail.files, signals: detail.signals)
            }
        }
        if dataSourceMode != .unixSocketRPC {
            _ = await localBackend.toggleFavorite(assetId: assetId)
        }
        await syncAssetUpdateToDaemon(localAssetId: assetId, isFavorite: nowFav)
        if !nowFav && selection == .album("smart-favorites") {
            await refreshAssets()
        }
    }

    func setRating(assetId: String, rating: Int) async {
        let clamped = max(0, min(5, rating))
        if let idx = assetIndexById[assetId], idx < assets.count {
            assets[idx].rating = clamped
        }
        if let cIdx = cachedAllAssetIndexById[assetId], cIdx < cachedAllAssets.count {
            cachedAllAssets[cIdx].rating = clamped
        }
        if let detail = selectionState.validDetail(for: assetId) {
            var updated = detail.asset
            updated.rating = clamped
            selectionState.selectedAssetDetail = AssetsDetailResult(asset: updated, files: detail.files, signals: detail.signals)
        }
        if dataSourceMode != .unixSocketRPC {
            if dataSourceMode == .localFolder { await cacheCurrentRating(assetId: assetId) }
            _ = await localBackend.setRating(assetId: assetId, rating: clamped)
        }
        await syncAssetUpdateToDaemon(localAssetId: assetId, rating: clamped)
    }

    func revealInFinder(assetId: String) async {
        if let path = await resolveLocalFilePath(for: assetId) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        } else {
            showToast("当前无法定位原文件", isError: true)
        }
    }
}
