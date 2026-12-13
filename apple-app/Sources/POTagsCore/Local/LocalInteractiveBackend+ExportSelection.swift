import Foundation

extension LocalInteractiveBackend {
    /// Unlike the lightbox path map, selection metadata must survive unplugging
    /// a drive. Never open a file here; the daemon revalidates the full group.
    public func indexedExportPaths(for ids: [String]) throws -> [String] {
        try ids.map { id in
            guard assetsById[id] != nil, !vaultedAssetIds.contains(id),
                  let path = assetFileURLById[id], path.hasPrefix("/") else {
                throw POTagsBackendError.invalidState("有原片尚未匹配到索引，请同步图库后再试")
            }
            return path
        }
    }
}
