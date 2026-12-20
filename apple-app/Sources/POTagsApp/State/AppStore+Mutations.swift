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
                ?? daemonBridge.daemonAssetIdByAbsPath[POTagsDaemonPaths.standardizeFile(targetPath)]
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
        if dataSourceMode == .unixSocketRPC { return await resolveLiveVideoPathFromRPC(for: assetId) }
        return await localBackend.resolveLiveVideoPath(for: assetId)
    }

    func renamePerson(personId: String, newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if dataSourceMode == .unixSocketRPC || (personId.hasPrefix("person-") && rpcConnected) {
            let willMerge = people.contains(where: { $0.personId != personId && $0.name == trimmed })
            do {
                _ = try await rpcBackend.peopleUpdate(
                    PeopleUpdateParams(
                        personId: personId,
                        action: "rename",
                        libraryId: effectiveDaemonLibraryId,
                        name: trimmed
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

        if dataSourceMode == .unixSocketRPC || (sourceId.hasPrefix("person-") && targetId.hasPrefix("person-") && rpcConnected) {
            let sourcePerson = people.first(where: { $0.personId == sourceId })
            let targetPerson = people.first(where: { $0.personId == targetId })
            guard let rawAnchor = sourcePerson?.coverAssetId
                ?? sourcePerson?.assetIds.first
                ?? targetPerson?.coverAssetId
                ?? targetPerson?.assetIds.first
                ?? assets.first?.assetId else {
                showToast("未找到可关联的人物照片", isError: true)
                return
            }
            let anchorAssetId: String
            if dataSourceMode == .unixSocketRPC {
                anchorAssetId = rawAnchor
            } else if let libId = effectiveDaemonLibraryId,
                      let idx = cachedAllAssetIndexById[rawAnchor], idx < cachedAllAssets.count,
                      let remote = await resolveDaemonAssetId(for: cachedAllAssets[idx], libraryId: libId) {
                anchorAssetId = remote
            } else {
                anchorAssetId = rawAnchor
            }
            do {
                _ = try await rpcBackend.assetsUpsertSignal(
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
        if case .person(let activeId) = selection {
            if activeId == sourceId { selectDestination(.person(targetId)) }
            else if activeId == targetId { await refreshAssets() }
        }
        if showInspector { triggerSelectedAssetDetailRefresh() }
        showToast("已合并至「\(targetName)」并更新人物模型")
    }

    func unassignAssetFromPerson(assetId: String, personId: String) async {
        await performBatchUnassignFromPerson([assetId], personId: personId)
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

    @discardableResult
    func mountNewReadOnlyDirectory(path: String) async -> Result<String, POTagsBackendError> {
        let name = URL(fileURLWithPath: path).lastPathComponent
        if dataSourceMode == .localFolder {
            do {
                final class ThrottleBox: @unchecked Sendable {
                    private let lock = NSLock(); private var last: CFAbsoluteTime = 0
                    func allow(interval: CFAbsoluteTime) -> Bool {
                        lock.lock(); defer { lock.unlock() }
                        let now = CFAbsoluteTimeGetCurrent()
                        guard now - last >= interval else { return false }
                        last = now; return true
                    }
                }
                let throttle = ThrottleBox()
                _ = try await localBackend.mountRootStreaming(
                    LibraryMountRootParams(libraryId: activeLibraryId, absPath: path, displayName: name, autoIngestNew: true),
                    onBatchReady: { [weak self] in guard throttle.allow(interval: 0.45) else { return }; Task { @MainActor [weak self] in await self?.refreshAll() } },
                    onComplete: { [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            await self.refreshAll(); self.persistActiveLibrarySnapshotToRegistry()
                            self.showSuccessToast("导入目录已完成 · 已添加「\(name)」")
                        }
                    }
                )
                await refreshAlbumsAndRoots(); await refreshJobs()
                let stdPath = POTagsDaemonPaths.standardizeDirectory(path)
                Task { [weak self] in
                    guard let self, self.watchRoots.contains(where: { POTagsDaemonPaths.standardizeDirectory($0.absPath) == stdPath }) else { return }
                    await self.syncMountedRootToDaemon(path: path)
                    guard self.watchRoots.contains(where: { POTagsDaemonPaths.standardizeDirectory($0.absPath) == stdPath }) else { return }
                    await self.resumeBackgroundWorkersAfterMount(); self.persistActiveLibrarySnapshotToRegistry()
                }
                let msg = "已开始后台索引「\(name)」"
                showToast(msg); return .success(msg)
            } catch {
                showToast(error.localizedDescription, isError: true)
                return .failure(error as? POTagsBackendError ?? .invalidState(error.localizedDescription))
            }
        }
        do {
            _ = try await activeClient.libraryMountRoot(LibraryMountRootParams(libraryId: activeLibraryId, absPath: path, displayName: name, autoIngestNew: true))
            await refreshAlbumsAndRoots(); await refreshJobs(); await refreshAll(); persistActiveLibrarySnapshotToRegistry()
            let msg = "已添加目录「\(name)」，后台持续建立索引"
            showSuccessToast(msg); return .success(msg)
        } catch {
            showToast(error.localizedDescription, isError: true)
            return .failure(error as? POTagsBackendError ?? .invalidState(error.localizedDescription))
        }
    }

    /// 一键清空当前图库全部数据库索引、僵尸任务与缩略图缓存（绝不删除硬盘原片）。
    func clearActiveLibraryIndex() async -> Result<String, POTagsBackendError> {
        cancelBackgroundWorkers()
        if let libId = await resolveOrConnectDaemonLibraryId() {
            do {
                _ = try await rpcBackend.libraryClearIndex(LibraryClearIndexParams(libraryId: libId))
            } catch let err as POTagsBackendError {
                return .failure(err)
            } catch {
                return .failure(.invalidState(error.localizedDescription))
            }
            daemonBridge.daemonRoots = []
            daemonBridge.syncedRootPaths = []
            daemonBridge.daemonDetailCache.removeAll()
            daemonBridge.daemonAssetIdByAbsPath.removeAll()
            daemonBridge.daemonAbsPathByAssetId.removeAll()
            daemonBridge.daemonAssetIdsByFilename.removeAll()
            daemonBridge.lastIndexedAssetMapRefreshAt = .distantPast
        }
        if dataSourceMode != .unixSocketRPC { await localBackend.clearAllIndex() }
        ThumbnailCache.shared.clearAll()
        watchRoots = []; assets = []; cachedAllAssets = []; gridItems = []; offlineItemsInCurrentScope = []
        assetIndexById = [:]; cachedAllAssetIndexById = [:]
        localFilePathMap = [:]; allFilePathMap = [:]; assetIdByStandardizedPath = [:]
        people = []; selectionState.clear(); lightboxAssetId = nil
        totalLibraryAssetCount = 0; totalAssetCount = 0; photoCount = 0; videoCount = 0
        mediaCountSubtitle = "0 张照片"
        await refreshAll()
        await refreshJobs()
        persistActiveLibrarySnapshotToRegistry()
        let msg = "已清空当前图库全部索引与缓存（硬盘原片未改动）"
        showSuccessToast(msg)
        return .success(msg)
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
        guard inFlightFavoriteAssetIds.insert(assetId).inserted else { return }
        defer { inFlightFavoriteAssetIds.remove(assetId) }
        let source = currentSource
        guard let index = assetIndexById[assetId], index < assets.count else { return }
        let previousFav = assets[index].isFavorite
        let nowFav = !previousFav
        func apply(_ value: Bool) {
            guard let idx = assetIndexById[assetId], idx < assets.count, assets[idx].isFavorite != value else { return }
            assets[idx].isFavorite = value
            if idx < gridItems.count { gridItems[idx].isFavorite = value }
            if let cIdx = cachedAllAssetIndexById[assetId], cIdx < cachedAllAssets.count { cachedAllAssets[cIdx].isFavorite = value }
            if let favIdx = smartAlbums.firstIndex(where: { $0.albumId == "smart-favorites" }) {
                smartAlbums[favIdx].assetCount = max(0, smartAlbums[favIdx].assetCount + (value ? 1 : -1))
            }
            if let detail = selectionState.validDetail(for: assetId) {
                var updated = detail.asset; updated.isFavorite = value
                selectionState.selectedAssetDetail = AssetsDetailResult(asset: updated, files: detail.files, signals: detail.signals)
            }
        }
        apply(nowFav)
        if dataSourceMode == .unixSocketRPC {
            if !(await commitRPCEdit(assetId: assetId, isFavorite: nowFav)) {
                if currentSource == source { apply(previousFav) }
                return
            }
        } else {
            _ = await localBackend.toggleFavorite(assetId: assetId)
            guard currentSource == source else { return }
            await mirrorLocalEdit(assetId: assetId, isFavorite: nowFav)
        }
        guard currentSource == source else { return }
        if !nowFav && selection == .album("smart-favorites") { await refreshAssets() }
    }

    func setRating(assetId: String, rating: Int) async {
        let source = currentSource
        let clamped = max(0, min(5, rating))
        if dataSourceMode == .unixSocketRPC {
            guard await commitRPCEdit(assetId: assetId, rating: clamped) else { return }
        }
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
            guard currentSource == source else { return }
            await mirrorLocalEdit(assetId: assetId, rating: clamped)
        }
    }

    func revealInFinder(assetId: String) async {
        if let path = await resolveLocalFilePath(for: assetId) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        } else {
            showToast("当前无法定位原文件", isError: true)
        }
    }
}
