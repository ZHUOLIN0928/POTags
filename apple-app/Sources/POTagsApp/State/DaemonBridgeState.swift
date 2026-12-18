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
    public var videoSeekCommand: VideoSeekCommand = VideoSeekCommand()
    public let videoPlaybackSync = VideoPlaybackSyncState()
    public var suggestedMatchesByAssetId: [String: [SuggestedConceptMatch]] = [:]
    public var matchedVideoSegmentsByAssetId: [String: VideoSearchMatchedSegment] = [:]

    /// 主对齐映射：标准化绝对路径 -> 后端 `asset_id`
    @ObservationIgnored public var daemonAssetIdByAbsPath: [String: String] = [:]
    /// 反向对齐映射：后端 `asset_id` -> 标准化绝对路径
    @ObservationIgnored public var daemonAbsPathByAssetId: [String: String] = [:]
    /// 辅助索引：小写文件名 -> 后端 `asset_id` 列表（仅当文件名全库唯一时直接命中，撞名时强制按 `abs_path` 消歧）
    @ObservationIgnored public var daemonAssetIdsByFilename: [String: [String]] = [:]
    @ObservationIgnored public var daemonDetailCache: [String: AssetsDetailResult] = [:]
    @ObservationIgnored public var announcedCompletedDaemonJobKeys: Set<String> = []
    @ObservationIgnored public var lastIndexedAssetMapRefreshAt: Date = .distantPast

    public init() {}

    public var hasRunningOrQueuedDaemonJobs: Bool {
        daemonJobs.contains { $0.status == .running || $0.status == .queued }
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
        lastSyncMessage = nil
        suggestedMatchesByAssetId.removeAll()
        videoSeekCommand.cancel()
        videoPlaybackSync.clear()
        matchedVideoSegmentsByAssetId.removeAll()
        daemonAssetIdByAbsPath.removeAll()
        daemonAbsPathByAssetId.removeAll()
        daemonAssetIdsByFilename.removeAll()
        daemonDetailCache.removeAll()
        announcedCompletedDaemonJobKeys.removeAll()
        lastIndexedAssetMapRefreshAt = .distantPast
    }
}
