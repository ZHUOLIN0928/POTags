import Foundation
import SwiftUI
import POTagsCore

/// 隔离的本地 Rust `potagsd` 镜像同步桥状态：
/// - 维护当前绑定的独立库 DB / Socket / 日志路径与报错状态；
/// - 使用标准化 `abs_path` 作为本地资产与后端 `asset_id` 的主对齐键，消除多目录同名文件串图；
/// - 独立 `@Observable`，后台任务轮询与索引同步绝不牵连照片墙网格重绘。
@MainActor
@Observable
public final class DaemonBridgeState {
    public var daemonLibraryId: String?
    public var daemonDbPath: String?
    public var daemonSocketPath: String?
    public var daemonLogPath: String?
    public var lastDaemonError: String?
    public var syncedRootPaths: [String] = []
    public var daemonRoots: [WatchRootInfo] = []
    public var isSyncingLibrary: Bool = false
    public var lastSyncMessage: String?
    public var daemonJobs: [BackgroundJob] = []
    public var daemonModelsStatus: DaemonModelsStatus?
    public var coremlCircuitTrips: Int = 0
    public var isEventStreamSubscribed: Bool = false
    public var videoSeekCommand: VideoSeekCommand = VideoSeekCommand()
    public let videoPlaybackSync = VideoPlaybackSyncState()
    public var suggestedMatchesByAssetId: [String: [SuggestedConceptMatch]] = [:]
    public var matchedVideoSegmentsByAssetId: [String: VideoSearchMatchedSegment] = [:]

    public static let maxDetailCacheCount = 256

    /// 主对齐映射：标准化绝对路径 -> 后端 `asset_id`
    @ObservationIgnored public var daemonAssetIdByAbsPath: [String: String] = [:]
    /// 反向对齐映射：后端 `asset_id` -> 标准化绝对路径
    @ObservationIgnored public var daemonAbsPathByAssetId: [String: String] = [:]
    /// 辅助索引：小写文件名 -> 后端 `asset_id` 列表（仅当文件名全库唯一时直接命中，撞名时强制按 `abs_path` 消歧）
    @ObservationIgnored public var daemonAssetIdsByFilename: [String: [String]] = [:]
    @ObservationIgnored public var daemonDetailCache: [String: AssetsDetailResult] = [:]
    @ObservationIgnored private var daemonDetailCacheOrder: [String] = []
    @ObservationIgnored public var localFilenameCounts: [String: Int] = [:]
    @ObservationIgnored private var localFilenameCountsSignature: (count: Int, firstId: String?, midId: String?, lastId: String?) = (-1, nil, nil, nil)
    @ObservationIgnored public var lastResourceMetricsAt: Date = .distantPast
    @ObservationIgnored public var lastResourceMetricsSnapshot: SystemResourceMetrics.Snapshot?
    @ObservationIgnored public var announcedCompletedDaemonJobKeys: Set<String> = []
    @ObservationIgnored public var lastIndexedAssetMapRefreshAt: Date = .distantPast
    @ObservationIgnored public var lastPushEventRefreshAt: Date = .distantPast
    @ObservationIgnored public var pushRefreshTask: Task<Void, Never>?

    public init() {}

    public var hasRunningOrQueuedDaemonJobs: Bool {
        daemonJobs.contains { $0.status == .running || $0.status == .queued }
    }

    public func cacheDaemonDetail(_ detail: AssetsDetailResult, for assetId: String) {
        if daemonDetailCache.isEmpty && !daemonDetailCacheOrder.isEmpty {
            daemonDetailCacheOrder.removeAll(keepingCapacity: true)
        }
        if daemonDetailCache[assetId] != nil, let idx = daemonDetailCacheOrder.firstIndex(of: assetId) {
            daemonDetailCacheOrder.remove(at: idx)
        }
        daemonDetailCache[assetId] = detail
        daemonDetailCacheOrder.append(assetId)
        while daemonDetailCacheOrder.count > Self.maxDetailCacheCount {
            let evicted = daemonDetailCacheOrder.removeFirst()
            daemonDetailCache.removeValue(forKey: evicted)
        }
    }

    public func clearDaemonDetailCache() {
        daemonDetailCache.removeAll()
        daemonDetailCacheOrder.removeAll()
    }

    public func cachedLocalFilenameCounts(for assets: [AssetSummary]) -> [String: Int] {
        let count = assets.count
        let sig = (
            count: count,
            firstId: assets.first?.assetId,
            midId: count > 2 ? assets[count / 2].assetId : nil,
            lastId: assets.last?.assetId
        )
        if sig.count == localFilenameCountsSignature.count
            && sig.firstId == localFilenameCountsSignature.firstId
            && sig.midId == localFilenameCountsSignature.midId
            && sig.lastId == localFilenameCountsSignature.lastId
            && localFilenameCounts.isEmpty == assets.isEmpty {
            return localFilenameCounts
        }
        var counts: [String: Int] = Dictionary(minimumCapacity: count)
        for asset in assets {
            counts[asset.primaryFilename.lowercased(), default: 0] += 1
        }
        localFilenameCounts = counts
        localFilenameCountsSignature = sig
        return counts
    }

    public func storeLocalFilenameCounts(_ counts: [String: Int], for assets: [AssetSummary]) {
        let count = assets.count
        localFilenameCounts = counts
        localFilenameCountsSignature = (
            count: count,
            firstId: assets.first?.assetId,
            midId: count > 2 ? assets[count / 2].assetId : nil,
            lastId: assets.last?.assetId
        )
    }

    public func resetForNewLibrary() {
        daemonLibraryId = nil
        daemonDbPath = nil
        daemonSocketPath = nil
        daemonLogPath = nil
        lastDaemonError = nil
        syncedRootPaths = []
        daemonRoots = []
        daemonJobs = []
        daemonModelsStatus = nil
        coremlCircuitTrips = 0
        isEventStreamSubscribed = false
        lastSyncMessage = nil
        suggestedMatchesByAssetId.removeAll()
        videoSeekCommand.cancel()
        videoPlaybackSync.clear()
        matchedVideoSegmentsByAssetId.removeAll()
        daemonAssetIdByAbsPath.removeAll()
        daemonAbsPathByAssetId.removeAll()
        daemonAssetIdsByFilename.removeAll()
        clearDaemonDetailCache()
        localFilenameCounts.removeAll()
        localFilenameCountsSignature = (-1, nil, nil, nil)
        lastResourceMetricsAt = .distantPast
        lastResourceMetricsSnapshot = nil
        announcedCompletedDaemonJobKeys.removeAll()
        lastIndexedAssetMapRefreshAt = .distantPast
        lastPushEventRefreshAt = .distantPast
        pushRefreshTask?.cancel()
        pushRefreshTask = nil
    }
}
