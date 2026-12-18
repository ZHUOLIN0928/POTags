import Foundation
import SwiftUI

/// 隔离的视频当前播放进度同步状态：
/// - 仅由播放器节流写入（~200ms 粒度），仅供时间轴检视卡与字幕条订阅，绝不触发外层照片墙或大图胶片带重绘。
@MainActor
@Observable
public final class VideoPlaybackSyncState {
    public var assetId: String?
    public var currentMs: Int = 0
    public var durationMs: Int = 0
    public var isPlaying: Bool = false

    public init() {}

    public func update(assetId: String, currentSeconds: Double, durationSeconds: Double, isPlaying: Bool) {
        let nextCurrent = max(0, Int((currentSeconds * 1000).rounded()))
        let nextDuration = max(0, Int((durationSeconds * 1000).rounded()))
        if self.assetId != assetId {
            self.assetId = assetId
            self.currentMs = nextCurrent
            self.durationMs = nextDuration
            self.isPlaying = isPlaying
            return
        }
        if abs(self.currentMs - nextCurrent) >= 180 || self.isPlaying != isPlaying || abs(self.durationMs - nextDuration) >= 500 {
            self.currentMs = nextCurrent
            self.durationMs = nextDuration
            self.isPlaying = isPlaying
        }
    }

    public func clear(ifMatching targetAssetId: String? = nil) {
        if let targetAssetId, assetId != targetAssetId { return }
        assetId = nil
        currentMs = 0
        durationMs = 0
        isPlaying = false
    }

    public func activeSegmentIndex(in timeline: VideoTimelinePresentation?, for targetAssetId: String) -> Int? {
        guard assetId == targetAssetId, let segments = timeline?.segments, !segments.isEmpty else { return nil }
        if let exact = segments.first(where: { currentMs >= $0.startMs && currentMs <= max($0.endMs, $0.startMs + 500) }) {
            return exact.segmentIndex
        }
        return segments.last(where: { $0.startMs <= currentMs })?.segmentIndex
    }

    public func activeTranscriptSegment(in timeline: VideoTimelinePresentation?, for targetAssetId: String) -> VideoTranscriptSegmentPresentation? {
        guard assetId == targetAssetId, let segs = timeline?.transcript?.segments, !segs.isEmpty else { return nil }
        return segs.first(where: { currentMs >= $0.startMs && currentMs <= max($0.endMs, $0.startMs + 800) })
    }
}
