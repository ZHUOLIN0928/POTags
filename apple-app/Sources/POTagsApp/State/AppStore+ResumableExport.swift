import Foundation
import POTagsCore

@MainActor
extension AppStore {
    func resumableExports(in libraryId: String) async throws -> [ResumableExport] {
        guard libraryToolsID == libraryId else { throw POTagsBackendError.invalidState("资源库已切换") }
        return try await rpcBackend.listResumableExports(libraryId: libraryId)
    }

    func exportSelectedOriginals(to path: String, in libraryId: String) async throws {
        guard libraryToolsID == libraryId else { throw POTagsBackendError.invalidState("资源库已切换") }
        let ids = selectionState.selectedAssetIds.sorted()
        guard !ids.isEmpty, ids.allSatisfy({ assetIndexById[$0] != nil }) else {
            throw POTagsBackendError.invalidState("所选照片已变化，请重新选择")
        }
        let selection: ExportSelection
        switch dataSourceMode {
        case .localFolder:
            let paths = try await localBackend.indexedExportPaths(for: ids)
            guard libraryToolsID == libraryId, dataSourceMode == .localFolder,
                  ids == selectionState.selectedAssetIds.sorted() else {
                throw POTagsBackendError.invalidState("资源库或所选照片已变化，请重新选择")
            }
            selection = .originalPaths(paths)
        case .unixSocketRPC:
            selection = .assets(ids)
        case .goldenFixtures:
            throw POTagsBackendError.invalidState("示例图库不支持导出原片")
        }
        _ = try await rpcBackend.startResumableExport(libraryId: libraryId, selection: selection, targetPath: path)
    }

    func resumeExport(_ item: ResumableExport, in libraryId: String) async throws {
        guard libraryToolsID == libraryId else { throw POTagsBackendError.invalidState("资源库已切换") }
        try await rpcBackend.resumeExport(libraryId: libraryId, exportId: item.id)
    }

    func dismissExport(_ item: ResumableExport, in libraryId: String) async throws {
        guard libraryToolsID == libraryId else { throw POTagsBackendError.invalidState("资源库已切换") }
        try await rpcBackend.dismissExport(libraryId: libraryId, exportId: item.id)
    }
}
