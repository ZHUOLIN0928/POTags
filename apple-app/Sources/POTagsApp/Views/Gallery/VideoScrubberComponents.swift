import SwiftUI
import AVKit
import AVFoundation
import POTagsCore

/// 隔离的视频播放时钟（原生 `AVPlayer` 周期监听 + KVO，暂停零轮询、播放仅重绘进度条不牵连视频画布）
@MainActor
@Observable
final class VideoPlaybackClock {
    var currentTime: Double = 0
    var duration: Double = 0
    var isPlaying: Bool = false
    var isScrubbing: Bool = false
    var isItemReadyToPlay: Bool = false

    @ObservationIgnored private weak var observedPlayer: AVPlayer?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var isSeekInFlight: Bool = false
    @ObservationIgnored private var pendingSeekTime: Double?
    @ObservationIgnored var onTick: ((Double, Double, Bool) -> Void)?

    func attach(to player: AVPlayer) {
        detach()
        observedPlayer = player
        isPlaying = player.timeControlStatus == .playing
        isItemReadyToPlay = player.currentItem?.status == .readyToPlay
        let initialSec = CMTimeGetSeconds(player.currentTime())
        currentTime = (initialSec.isFinite && initialSec >= 0) ? initialSec : 0
        onTick?(currentTime, duration, isPlaying)

        let interval = CMTime(seconds: 0.1, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isScrubbing else { return }
                let sec = CMTimeGetSeconds(time)
                guard sec.isFinite && sec >= 0 else { return }
                let clamped = self.duration > 0 ? min(self.duration, sec) : sec
                if abs(self.currentTime - clamped) >= 0.04 {
                    self.currentTime = clamped
                    self.onTick?(clamped, self.duration, self.isPlaying)
                }
            }
        }

        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let playingNow = p.timeControlStatus == .playing
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isPlaying != playingNow {
                    self.isPlaying = playingNow
                    self.onTick?(self.currentTime, self.duration, playingNow)
                }
            }
        }

        if let item = player.currentItem {
            itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
                let ready = observedItem.status == .readyToPlay
                Task { @MainActor [weak self] in
                    guard let self, self.isItemReadyToPlay != ready else { return }
                    self.isItemReadyToPlay = ready
                }
            }
        }
    }

    func scrubSeek(to seconds: Double, on player: AVPlayer) {
        let clamped = duration > 0 ? min(duration, max(0, seconds)) : max(0, seconds)
        if isSeekInFlight {
            pendingSeekTime = clamped
            return
        }
        isSeekInFlight = true
        pendingSeekTime = nil
        let cm = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] _ in
            Task { @MainActor [weak self, weak player] in
                guard let self else { return }
                self.isSeekInFlight = false
                if let next = self.pendingSeekTime, let player, self.observedPlayer === player {
                    self.scrubSeek(to: next, on: player)
                }
            }
        }
    }

    func detach() {
        if let obs = timeObserver, let player = observedPlayer {
            player.removeTimeObserver(obs)
        }
        timeObserver = nil
        statusObservation?.invalidate()
        statusObservation = nil
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        isItemReadyToPlay = false
        isSeekInFlight = false
        pendingSeekTime = nil
        observedPlayer = nil
    }
}

/// 隔离的时间轴与时间戳条：仅订阅 `VideoPlaybackClock`，播放期间 0 次重算外层视频画布与手势树
struct VideoPlaybackTimelineBar: View {
    let clock: VideoPlaybackClock
    var timeline: VideoTimelinePresentation? = nil
    var searchJumps: [VideoSearchMatchedSegment] = []
    let onScrub: (Double, Bool) -> Void

    private var segmentCutRatios: [Double] {
        guard let timeline, timeline.segments.count > 1 else { return [] }
        let totalMs = max(Double(timeline.durationMs), clock.duration * 1000.0)
        guard totalMs > 500 else { return [] }
        return timeline.segments.dropFirst().compactMap { seg in
            let r = Double(seg.startMs) / totalMs
            return (r > 0.015 && r < 0.985) ? r : nil
        }
    }

    private var searchHitRatios: [Double] {
        guard !searchJumps.isEmpty else { return [] }
        let totalMs = max(Double(timeline?.durationMs ?? 0), clock.duration * 1000.0)
        guard totalMs > 500 else { return [] }
        return searchJumps.map { max(0.01, min(0.99, Double($0.jumpMs) / totalMs)) }
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(Self.formatSeconds(clock.currentTime))
                .font(POTagsTheme.fontCaption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 38, alignment: .trailing)

            ThickCapsuleScrubber(
                value: clock.currentTime,
                total: max(0.1, clock.duration),
                segmentMarkers: segmentCutRatios,
                highlightMarkers: searchHitRatios,
                timeline: timeline,
                onScrub: onScrub
            )

            Text(Self.formatSeconds(clock.duration))
                .font(POTagsTheme.fontCaption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 38, alignment: .leading)
        }
    }

    static func formatSeconds(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

/// Apple 风格粗圆角胶囊进度轨（常态 8pt，悬停/拖拽平滑增厚至 11pt，内嵌场景切镜刻度、搜索命中黄标与悬停预览气泡）
struct ThickCapsuleScrubber: View {
    let value: Double
    let total: Double
    var segmentMarkers: [Double] = []
    var highlightMarkers: [Double] = []
    var timeline: VideoTimelinePresentation? = nil
    let onScrub: (Double, Bool) -> Void

    @ViewState private var isHovered: Bool = false
    @ViewState private var isDragging: Bool = false
    @ViewState private var hoverRatio: Double? = nil

    var body: some View {
        let ratio = max(0.0, min(1.0, total > 0 ? value / total : 0))
        let trackHeight: CGFloat = (isHovered || isDragging) ? 11 : 8

        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.20))
                    .frame(height: trackHeight)

                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(isDragging ? 1.0 : 0.88))
                    .frame(width: max(trackHeight, geo.size.width * ratio), height: trackHeight)

                // 场景切镜分隔刻度
                ForEach(Array(segmentMarkers.enumerated()), id: \.offset) { _, mark in
                    Rectangle()
                        .fill(Color.black.opacity(0.42))
                        .frame(width: 1.5, height: trackHeight)
                        .offset(x: geo.size.width * mark)
                        .allowsHitTesting(false)
                }

                // 搜索命中黄色标记点
                ForEach(Array(highlightMarkers.enumerated()), id: \.offset) { _, mark in
                    Circle()
                        .fill(POTagsTheme.searchHighlightYellow)
                        .frame(width: 6, height: 6)
                        .offset(x: max(2, min(geo.size.width - 8, geo.size.width * mark - 3)))
                        .allowsHitTesting(false)
                }
            }
            .frame(maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if let hr = hoverRatio, (isHovered || isDragging), total > 0.5 {
                    let xPos = max(36, min(geo.size.width - 36, geo.size.width * hr))
                    VideoScrubberHoverBadge(
                        hoverSeconds: hr * total,
                        duration: total,
                        timeline: timeline
                    )
                    .position(x: xPos, y: -22)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    isHovered = true
                    hoverRatio = max(0.0, min(1.0, loc.x / max(1, geo.size.width)))
                case .ended:
                    isHovered = false
                    if !isDragging { hoverRatio = nil }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        isDragging = true
                        let pct = max(0.0, min(1.0, drag.location.x / max(1, geo.size.width)))
                        hoverRatio = pct
                        onScrub(pct * total, true)
                    }
                    .onEnded { drag in
                        let pct = max(0.0, min(1.0, drag.location.x / max(1, geo.size.width)))
                        onScrub(pct * total, false)
                        isDragging = false
                        if !isHovered { hoverRatio = nil }
                    }
            )
            .animation(POTagsTheme.springHover, value: isHovered)
            .animation(POTagsTheme.springHover, value: isDragging)
        }
        .frame(height: 24)
    }
}

/// 纯 AVPlayerLayer 无框视频渲染面（绝不吞噬双击缩放手势、100% 跟随胶片带 120Hz 平滑滑页）
struct BorderlessVideoSurface: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> VideoLayerHostView {
        let view = VideoLayerHostView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: VideoLayerHostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }

    final class VideoLayerHostView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.clear.cgColor
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = NSColor.clear.cgColor
            layer?.addSublayer(playerLayer)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? {
            // 鼠标事件全部交还给 SwiftUI 画布层，确保双击放大、双指缩放与单击沉浸 100% 生效
            nil
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }
}
