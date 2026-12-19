import Foundation
import POTagsCore

/// 脱机资产隔离、仅在线统计与外置卷名解析辅助扩展
@MainActor
public extension AppStore {
    var shouldIsolateOfflineInCurrentView: Bool {
        let albumId: String? = {
            if case .album(let id) = selection { return id }
            return nil
        }()
        return OfflineAssetPartitioner.shouldIsolateOffline(
            destinationAlbumId: albumId,
            filterSourceIsOffline: gridFilter.source == .offline
        )
    }

    /// 将当前范围的资产列表按联机状态拆分为主网格可见项与底部折叠脱机列表项。
    func partitionAssetsForCurrentScope(
        _ fetched: [AssetSummary]
    ) -> (visible: [AssetSummary], offlineRows: [OfflineAssetRowItem]) {
        let partition = OfflineAssetPartitioner.partition(
            fetched,
            isolateOffline: shouldIsolateOfflineInCurrentView
        )
        guard !partition.offline.isEmpty else {
            return (partition.online, [])
        }
        let previewDirectory = dataSourceMode == .unixSocketRPC ? activeLibraryDbDir : nil
        let offlineRows = partition.offline.map { asset in
            OfflineAssetPartitioner.makeRowItem(
                from: asset,
                watchRoots: watchRoots,
                daemonRoots: daemonBridge.daemonRoots,
                previewDirectory: previewDirectory
            )
        }
        return (partition.online, offlineRows)
    }

    func resolveOfflineVolumeName(for asset: AssetSummary) -> String {
        OfflineAssetPartitioner.resolveVolumeName(
            for: asset,
            watchRoots: watchRoots,
            daemonRoots: daemonBridge.daemonRoots
        )
    }

    /// 在拥有完整资产快照时，统一把侧栏「全部照片」、智能分类与自定义相簿计数修正为仅统计在线项
    /// （唯一例外：`smart-offline` 仍精确统计脱机项）。
    func reconcileSidebarCountsForOnlineOnly() {
        guard !cachedAllAssets.isEmpty else { return }
        let onlineCount = OfflineAssetPartitioner.onlineOnlyLibraryCount(
            roots: watchRoots,
            snapshotAssets: cachedAllAssets
        )
        if totalLibraryAssetCount != onlineCount {
            totalLibraryAssetCount = onlineCount
        }
        if dataSourceMode != .unixSocketRPC {
            let updatedSmart = OfflineAssetPartitioner.reconcileSmartAlbumsForOnlineOnly(
                smartAlbums,
                allAssets: cachedAllAssets,
                favoritePeopleCount: favoritePeople.count
            )
            if smartAlbums != updatedSmart {
                smartAlbums = updatedSmart
            }
            let updatedUser = OfflineAssetPartitioner.reconcileUserAlbumsForOnlineOnly(
                userAlbums,
                allAssets: cachedAllAssets,
                albumMembers: cachedAlbumMembers
            )
            if userAlbums != updatedUser {
                userAlbums = updatedUser
            }
        }
    }
}
