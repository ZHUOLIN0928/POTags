import Foundation
import POTagsCore

/// 包 D 后端全量写操作与直连同步扩展（`assets.update` / `albums.*` / `people.*` / `jobs.toggle_pause|retry` / `library.list_roots`）
@MainActor
public extension AppStore {
    /// `.unixSocketRPC` 模式下加载后端真实监听目录与人物聚类（替代旧版清空逻辑）
    func refreshRPCRootsAndPeople() async {
        let source = currentSource
        let libId = activeLibraryId
        let rootsRes = try? await rpcBackend.libraryListRoots(LibraryListRootsParams(libraryId: libId))
        guard currentSource == source, !Task.isCancelled else { return }
        if let rootsRes {
            let mapped = rootsRes.roots.map { $0.toWatchRootInfo() }
            if watchRoots != mapped { watchRoots = mapped }
            daemonBridge.daemonRoots = mapped
            let onlineTotal = OfflineAssetPartitioner.onlineOnlyLibraryCount(roots: mapped, snapshotAssets: cachedAllAssets)
            if onlineTotal > 0 || cachedAllAssets.contains(where: { !$0.isOnline }) {
                totalLibraryAssetCount = onlineTotal
            }
        }
        if let peopleRes = try? await rpcBackend.peopleList(PeopleListParams(libraryId: libId, includeHidden: false)) {
            guard currentSource == source, !Task.isCancelled else { return }
            let mappedPeople: [PersonCluster] = peopleRes.people.map { p in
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
            if people != mappedPeople { people = mappedPeople }
            if hiddenPeopleCount != peopleRes.hiddenCount { hiddenPeopleCount = peopleRes.hiddenCount }
        }
    }

    /// `.unixSocketRPC` 模式下分页查询人物资产
    func fetchRPCPersonAssets(personId: String) async -> [AssetSummary] {
        guard let res = try? await rpcBackend.peopleAssets(
            PeopleAssetsParams(libraryId: activeLibraryId, personId: personId, limit: 1000)
        ) else {
            return []
        }
        return res.items
    }

    /// `.unixSocketRPC` 模式下按需解析真实原图绝对路径（消费包 D `assets.detail` `files[].abs_path`）
    func resolveRPCAssetFilePath(for assetId: String) async -> String? {
        if let cached = daemonBridge.daemonAbsPathByAssetId[assetId] {
            return cached
        }
        let source = currentSource
        if let detail = try? await rpcBackend.assetsDetail(AssetsDetailParams(assetId: assetId)) {
            guard currentSource == source, !Task.isCancelled else { return nil }
            recordDaemonDetailPaths(detail)
            return daemonBridge.daemonAbsPathByAssetId[assetId]
        }
        return nil
    }

    /// Direct mode has no local backing store: only show writes that potagsd accepted.
    func commitRPCEdit(assetId: String, isFavorite: Bool? = nil, rating: Int? = nil) async -> Bool {
        let source = currentSource
        do {
            _ = try await rpcBackend.assetsUpdate(
                AssetsUpdateParams(assetId: assetId, isFavorite: isFavorite, rating: rating)
            )
            return currentSource == source
        } catch {
            if currentSource == source { showToast("未能保存修改：\(error.localizedDescription)", isError: true) }
            return false
        }
    }

    /// A local filename alone does not identify a file. Verify the real path
    /// immediately before a write, even when each side has just one match.
    func mirrorLocalEdit(assetId: String, isFavorite: Bool? = nil, rating: Int? = nil) async {
        guard dataSourceMode == .localFolder, rpcConnected, let libId = daemonBridge.daemonLibraryId,
              let path = allFilePathMap[assetId] ?? localFilePathMap[assetId],
              let idx = cachedAllAssetIndexById[assetId], idx < cachedAllAssets.count else { return }
        let source = currentSource
        guard let remoteID = await resolveDaemonAssetId(for: cachedAllAssets[idx], libraryId: libId),
              currentSource == source, libId == daemonBridge.daemonLibraryId else { return }
        do {
            let detail = try await rpcBackend.assetsDetail(AssetsDetailParams(assetId: remoteID))
            guard currentSource == source, libId == daemonBridge.daemonLibraryId else { return }
            guard DaemonLibraryBinding.matches(detail, assetId: remoteID, filePath: path) else {
                showToast("文件路径不一致，修改只保存在本地", isError: true)
                return
            }
            _ = try await rpcBackend.assetsUpdate(
                AssetsUpdateParams(assetId: remoteID, isFavorite: isFavorite, rating: rating)
            )
        } catch {
            if currentSource == source { showToast("修改只保存在本地：\(error.localizedDescription)", isError: true) }
        }
    }

    // MARK: - RPC Mode Album / People / Job Write Handlers

    func performRPCAlbumCreate(title: String, initialAssetIds: [String]) async {
        do {
            let album = try await rpcBackend.albumsCreate(AlbumsCreateParams(libraryId: activeLibraryId, title: title))
            if !initialAssetIds.isEmpty {
                _ = try await rpcBackend.albumsAddAssets(
                    AlbumsModifyAssetsParams(albumId: album.albumId, assetIds: initialAssetIds)
                )
            }
            await refreshAlbumsAndRoots()
            selectDestination(.album(album.albumId))
            showToast(initialAssetIds.isEmpty ? "已创建相簿「\(album.title)」" : "已创建「\(album.title)」并加入 \(initialAssetIds.count) 项")
        } catch {
            showToast("创建相簿失败：\(error.localizedDescription)", isError: true)
        }
    }

    func performRPCAlbumRename(albumId: String, newTitle: String) async {
        do {
            _ = try await rpcBackend.albumsRename(AlbumsRenameParams(albumId: albumId, title: newTitle))
            await refreshAlbumsAndRoots()
            showToast("已重命名相簿为「\(newTitle)」")
        } catch {
            showToast("重命名相簿失败：\(error.localizedDescription)", isError: true)
        }
    }

    func performRPCAlbumDelete(albumId: String) async {
        let name = userAlbums.first(where: { $0.albumId == albumId })?.title ?? "相簿"
        do {
            _ = try await rpcBackend.albumsDelete(AlbumsDeleteParams(albumId: albumId))
            if selection == .album(albumId) { selectDestination(.allPhotos) }
            await refreshAlbumsAndRoots()
            showToast("已删除相簿「\(name)」")
        } catch {
            showToast("删除相簿失败：\(error.localizedDescription)", isError: true)
        }
    }

    func performRPCAlbumAddAssets(_ assetIds: [String], toAlbum albumId: String) async {
        do {
            let res = try await rpcBackend.albumsAddAssets(AlbumsModifyAssetsParams(albumId: albumId, assetIds: assetIds))
            await refreshAlbumsAndRoots()
            if selection == .album(albumId) { await refreshAssets() }
            if let name = userAlbums.first(where: { $0.albumId == albumId })?.title {
                showToast("已将 \(res.added) 项加入「\(name)」")
            }
        } catch {
            showToast("加入相簿失败：\(error.localizedDescription)", isError: true)
        }
    }

    func performRPCAlbumRemoveAssets(_ assetIds: [String], fromAlbum albumId: String) async {
        do {
            let res = try await rpcBackend.albumsRemoveAssets(AlbumsModifyAssetsParams(albumId: albumId, assetIds: assetIds))
            await refreshAlbumsAndRoots()
            await refreshAssets()
            showToast("已从当前相簿移出 \(res.removed) 项")
        } catch {
            showToast("移出相簿失败：\(error.localizedDescription)", isError: true)
        }
    }

    func performRPCPeopleUpdate(personId: String?, action: String, toastMessage: String) async {
        do {
            _ = try await rpcBackend.peopleUpdate(
                PeopleUpdateParams(personId: personId, action: action, libraryId: activeLibraryId)
            )
            await refreshAlbumsAndRoots()
            if action == "hide", let pid = personId, case .person(let activeId) = selection, activeId == pid {
                selectDestination(.people)
            }
            showToast(toastMessage)
        } catch {
            showToast("操作失败：\(error.localizedDescription)", isError: true)
        }
    }
}
