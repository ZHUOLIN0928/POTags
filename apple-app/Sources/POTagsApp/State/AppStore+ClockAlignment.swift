import Foundation
import POTagsCore

/// Keep a sheet pinned to the client and catalog in which the user opened it.
/// Never resolve a selected local asset by filename or by a temporary local ID.
struct ClockSession {
    let client: UnixSocketRPCBackend
    let libraryID: String
    let localID: String
    let mode: DataSourceMode
    let directory: String

    @MainActor
    init?(_ store: AppStore) {
        guard let bound = store.libraryToolsID else { return nil }
        client = store.rpcBackend
        libraryID = bound
        localID = store.activeLibraryId
        mode = store.dataSourceMode
        directory = store.activeLibraryDbDir
    }

    @MainActor
    func validate(_ store: AppStore) throws {
        guard client === store.rpcBackend, libraryID == store.libraryToolsID,
              localID == store.activeLibraryId, directory == store.activeLibraryDbDir,
              mode == store.dataSourceMode, !Task.isCancelled else {
            throw POTagsBackendError.invalidState("资源库已切换，请重新打开多机对时")
        }
    }

    @MainActor
    func anchor(_ photo: AssetSummary, in store: AppStore) throws -> ClockRequest.Anchor {
        try validate(store)
        if mode == .unixSocketRPC { return .catalog(photo.assetId) }
        guard photo.originLibraryId == localID,
              let path = store.allFilePathMap[photo.assetId] ?? store.localFilePathMap[photo.assetId],
              let file = photo.files?.first(where: { $0.role == .primary }) else {
            throw POTagsBackendError.invalidState("未能匹配本库原片，请检查目录和索引")
        }
        return .local(path: path, byteSize: file.byteSize)
    }
}

@MainActor
extension AppStore {
    var clockSelection: [AssetSummary] {
        guard selectionState.selectionCount == 2 else { return [] }
        let target = selectionState.primarySelectedAssetId
        return selectionState.selectedAssetIds.compactMap { id -> AssetSummary? in
            guard let index = assetIndexById[id], assets.indices.contains(index),
                  assets[index].assetId == id, assets[index].mediaKind != .video else { return nil }
            return assets[index]
        }.sorted { lhs, rhs in
            if lhs.id == target || rhs.id == target { return rhs.id == target && lhs.id != target }
            return lhs.id < rhs.id
        }
    }

    /// Refresh the default local mirror from the same SQLite state used by
    /// socket mode. No local-only mutations or delayed writes to a new library.
    func restoreClockProjection(refreshVisible: Bool) async {
        guard dataSourceMode == .localFolder, let session = ClockSession(self) else { return }
        do {
            let changed = try await mirrorClockProjection(session)
            if changed && refreshVisible { try await refreshAfterClockEdit(session) }
        } catch POTagsBackendError.rpc(.methodNotFound, _, _) {
            // Opening a legacy daemon remains possible; an explicit request
            // from the sheet will still surface the unsupported method.
        } catch {
            guard session.client === rpcBackend, session.libraryID == libraryToolsID else { return }
            showToast("无法恢复对时记录：\(error.localizedDescription)", isError: true)
        }
    }

    private func mirrorClockProjection(_ session: ClockSession) async throws -> Bool {
        try session.validate(self)
        let meta = await localBackend.currentLibraryMetadata()
        guard meta.dbDir == session.directory else {
            throw POTagsBackendError.invalidState("本地索引已切换")
        }
        let history = try await session.client.clockHistory(libraryID: session.libraryID, includeProjection: true)
        try session.validate(self)
        return await localBackend.mirrorClockChanges(history.changes, localID: meta.id, dbDir: meta.dbDir)
    }

    private func refreshAfterClockEdit(_ session: ClockSession) async throws {
        try session.validate(self)
        refreshAssetsTask?.cancel()
        detailRefreshTask?.cancel()
        selectionState.selectedAssetDetail = nil
        daemonBridge.daemonDetailCache.removeAll()
        await refreshAlbumsAndRoots()
        try session.validate(self)
        await refreshAssets()
    }

    func finishClockEdit(_ session: ClockSession, message: String) async {
        do {
            if session.mode == .localFolder { _ = try await mirrorClockProjection(session) }
            try await refreshAfterClockEdit(session)
            try session.validate(self)
            showSuccessToast(message)
        } catch {
            guard session.client === rpcBackend, session.libraryID == libraryToolsID else { return }
            showToast("\(message)，请重新打开图库刷新时间轴", isError: true)
        }
    }
}
