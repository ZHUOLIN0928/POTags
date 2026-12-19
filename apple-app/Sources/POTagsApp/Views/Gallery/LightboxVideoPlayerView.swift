import SwiftUI
import AVKit
import AVFoundation
import POTagsCore

/// 原生无框居中视频画布 + Apple 风格粗轨液态玻璃悬浮控制条：
/// - 底层保留视频首帧海报图无缝淡入，切到视频零黑屏闪烁；
/// - 支持双击放大/还原 (`1× ↔ 2×`) 与双指捏合/拖拽平移；
/// - 粗胶囊进度轨（悬停/拖动平滑增厚）、倍速调节 (`0.5×–2×`) 与像素锁位可变音量动画图标。
struct LightboxVideoPlayerView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let player: AVPlayer
    let assetId: String
    let posterImage: CGImage?
    let isImmersive: Bool
    let isSensitiveProtected: Bool
    let timeline: VideoTimelinePresentation?
    let searchJumps: [VideoSearchMatchedSegment]
    let playbackSync: VideoPlaybackSyncState
    let seekCommand: VideoSeekCommand
    let takeVideoSeek: (VideoSeekCommand) -> VideoSeekCommand?
    let onZoomStateChange: (CGFloat, Bool) -> Void
    let onTapCanvas: () -> Void

    @ViewState private var clock = VideoPlaybackClock()
    @ViewState private var isVideoReady: Bool = false
    @ViewState private var isMuted: Bool = false
    @ViewState private var volume: Double = 1.0
    @ViewState private var playbackRate: Double = 1.0
    @ViewState private var showVolumePopover: Bool = false
    @ViewState private var showSpeedPopover: Bool = false
    @ViewState private var showLiveCaptions: Bool = true
    @ViewState private var showQuickJumpDock: Bool = true
    @ViewState private var isMouseAwake: Bool = false
    @ViewState private var isHoveringControls: Bool = false
    @ViewState private var idleHideTask: Task<Void, Never>?
    @ViewState private var pendingSeekCommand: VideoSeekCommand?

    // 视频缩放与平移态
    @ViewState private var baseZoomScale: CGFloat = 1.0
    @ViewState private var pinchFactor: CGFloat = 1.0
    @ViewState private var isPinching: Bool = false
    @ViewState private var baseOffset: CGSize = .zero
    @ViewState private var dragDelta: CGSize = .zero
    @ViewState private var stageSize: CGSize = CGSize(width: 1000, height: 700)

    private let availableRates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    private var effectiveZoom: CGFloat {
        let raw = baseZoomScale * pinchFactor
        return isPinching ? max(0.92, min(4.2, raw)) : max(1.0, min(4.0, raw))
    }

    private var isZoomedIn: Bool { effectiveZoom > 1.02 }

    private var effectiveOffset: CGSize {
        guard effectiveZoom > 1.01 else { return .zero }
        return CGSize(width: baseOffset.width + dragDelta.width, height: baseOffset.height + dragDelta.height)
    }

    private var hasQuickJumpData: Bool {
        !searchJumps.isEmpty
            || !(timeline?.segments.isEmpty ?? true)
            || !(timeline?.transcript?.segments.isEmpty ?? true)
    }

    private var shouldShowControls: Bool {
        guard !isPinching else { return false }
        if !isImmersive { return true }
        return isMouseAwake || clock.isScrubbing || isHoveringControls || !clock.isPlaying || showSpeedPopover || showVolumePopover
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ZStack {
                if let posterImage {
                    Image(decorative: posterImage, scale: 1.0)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(isVideoReady ? 0.0 : 1.0)
                }

                BorderlessVideoSurface(player: player)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(isVideoReady ? 1.0 : 0.0)
            }
            .blur(radius: isSensitiveProtected ? 34 : 0)
            .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: isVideoReady)
            .scaleEffect(effectiveZoom)
            .offset(effectiveOffset)
            .contentShape(Rectangle())
            .gesture(videoMagnifyGesture)
            .simultaneousGesture(isZoomedIn ? videoPanGesture : nil)
            .onTapGesture(count: 2) { toggleDoubleClickZoom() }
            .onTapGesture(count: 1) {
                if !isZoomedIn { onTapCanvas() }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                if size.width > 100 && size.height > 100 { stageSize = size }
            }

            VStack(spacing: 8) {
                VideoTimelineOverlayStrip(
                    assetId: assetId,
                    timeline: timeline,
                    playbackSync: playbackSync,
                    showLiveCaptions: showLiveCaptions
                )

                if shouldShowControls {
                    VStack(spacing: 8) {
                        liquidGlassControlBar

                        if showQuickJumpDock && hasQuickJumpData {
                            VideoQuickJumpDockView(
                                assetId: assetId,
                                timeline: timeline,
                                searchJumps: searchJumps,
                                playbackSync: playbackSync,
                                onSeekMilliseconds: { seekToMilliseconds($0, autoPlay: true) }
                            )
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                    }
                    .onHover { hovering in
                        isHoveringControls = hovering
                        if hovering {
                            idleHideTask?.cancel()
                            isMouseAwake = true
                        } else if isImmersive {
                            scheduleIdleHide()
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 18)
        }
        .onContinuousHover { phase in
            switch phase {
            case .active:
                wakeControls()
            case .ended:
                if isImmersive && !isHoveringControls && !clock.isScrubbing {
                    scheduleIdleHide(delay: 0.6)
                }
            }
        }
        .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: shouldShowControls)
        .onDisappear {
            idleHideTask?.cancel()
            clock.onTick = nil
            clock.detach()
            playbackSync.clear(ifMatching: assetId)
        }
        // The inspector can dispatch before the async lightbox load creates this player.
        .onChange(of: seekCommand, initial: true) { _, observed in
            guard observed.assetId == assetId, let cmd = takeVideoSeek(observed) else { return }
            if clock.duration > 0 || player.currentItem?.status == .readyToPlay { applySeekCommand(cmd) }
            else { pendingSeekCommand = cmd }
        }
        .onChange(of: clock.duration) { _, dur in
            if dur > 0, let cmd = pendingSeekCommand, cmd.assetId == assetId {
                pendingSeekCommand = nil; applySeekCommand(cmd)
            }
        }
        .task(id: ObjectIdentifier(player)) { await observePlayerState() }
    }

    private func wakeControls() {
        if !isMouseAwake {
            isMouseAwake = true
        }
        if isImmersive {
            scheduleIdleHide()
        }
    }

    private func scheduleIdleHide(delay: Double = 2.2) {
        idleHideTask?.cancel()
        idleHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            if isImmersive && clock.isPlaying && !clock.isScrubbing && !isHoveringControls && !showSpeedPopover && !showVolumePopover {
                isMouseAwake = false
            }
        }
    }

    private var liquidGlassControlBar: some View {
        HStack(spacing: 10) {
            Button(action: togglePlayback) {
                Image(systemName: clock.isPlaying ? "pause.fill" : "play.fill")
                    .font(POTagsTheme.iconRegular)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(ToolbarIconButtonStyle())
            .help(clock.isPlaying ? "暂停 (空格)" : "播放 (空格)")

            Button { skip(by: -10) } label: {
                Image(systemName: "gobackward.10")
                    .font(POTagsTheme.iconSmall)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(ToolbarIconButtonStyle())
            .help("后退 10 秒")

            VideoPlaybackTimelineBar(
                clock: clock,
                timeline: timeline,
                searchJumps: searchJumps
            ) { newVal, scrubbing in
                clock.isScrubbing = scrubbing
                clock.currentTime = newVal
                playbackSync.update(assetId: assetId, currentSeconds: newVal, durationSeconds: clock.duration, isPlaying: clock.isPlaying)
                let cm = CMTime(seconds: newVal, preferredTimescale: 600)
                player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
            }

            Button { skip(by: 10) } label: {
                Image(systemName: "goforward.10")
                    .font(POTagsTheme.iconSmall)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(ToolbarIconButtonStyle())
            .help("前进 10 秒")

            if timeline?.transcript?.hasTranscript == true {
                Button {
                    showLiveCaptions.toggle()
                } label: {
                    Image(systemName: showLiveCaptions ? "captions.bubble.fill" : "captions.bubble")
                        .font(POTagsTheme.iconSmall)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: showLiveCaptions))
                .help(showLiveCaptions ? "隐藏实时语音字幕" : "显示实时语音字幕")
            }

            if hasQuickJumpData {
                Button {
                    withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                        showQuickJumpDock.toggle()
                    }
                } label: {
                    Image(systemName: "list.bullet.below.rectangle")
                        .font(POTagsTheme.iconSmall)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: showQuickJumpDock))
                .help(showQuickJumpDock ? "收起快速跳转栏" : "展开快速跳转栏")
                .accessibilityLabel(showQuickJumpDock ? "收起快速跳转栏" : "展开快速跳转栏")
            }

            VideoSpeedPopoverButton(
                playbackRate: playbackRate,
                isPresented: $showSpeedPopover,
                availableRates: availableRates,
                onSelectRate: { setPlaybackRate($0) }
            )

            VideoVolumePopoverButton(
                isMuted: $isMuted,
                volume: $volume,
                isPresented: $showVolumePopover,
                onToggleMute: {
                    isMuted.toggle()
                    player.isMuted = isMuted
                },
                onScrubVolume: { val in
                    volume = val
                    isMuted = val <= 0.01
                    player.isMuted = isMuted
                    player.volume = Float(val)
                }
            )
        }
        .padding(.horizontal, 14)
        .frame(height: 50)
        .frame(maxWidth: 660)
        .nativeLiquidGlassCapsule(interactive: false, clear: false)
    }

    private var videoMagnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                isPinching = true
                pinchFactor = value.magnification
                onZoomStateChange(effectiveZoom, true)
            }
            .onEnded { value in
                let finalZoom = max(1.0, min(4.0, baseZoomScale * value.magnification))
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    isPinching = false
                    baseZoomScale = finalZoom < 1.12 ? 1.0 : finalZoom
                    baseOffset = finalZoom < 1.12 ? .zero : clampedOffset(baseOffset, for: finalZoom)
                    pinchFactor = 1.0
                    dragDelta = .zero
                }
                onZoomStateChange(finalZoom < 1.12 ? 1.0 : finalZoom, false)
            }
    }

    private var videoPanGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard effectiveZoom > 1.01 else { return }
                dragDelta = value.translation
            }
            .onEnded { value in
                guard effectiveZoom > 1.01 else { dragDelta = .zero; return }
                let next = clampedOffset(CGSize(width: baseOffset.width + value.translation.width, height: baseOffset.height + value.translation.height), for: effectiveZoom)
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    baseOffset = next
                    dragDelta = .zero
                }
            }
    }

    private func toggleDoubleClickZoom() {
        let target: CGFloat = isZoomedIn ? 1.0 : 2.0
        withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
            baseZoomScale = target; pinchFactor = 1.0; isPinching = false; baseOffset = .zero; dragDelta = .zero
        }
        onZoomStateChange(target, false)
    }

    private func clampedOffset(_ proposed: CGSize, for zoom: CGFloat) -> CGSize {
        let maxX = max(0, (zoom - 1.0) * stageSize.width * 0.5)
        let maxY = max(0, (zoom - 1.0) * stageSize.height * 0.5)
        return CGSize(width: max(-maxX, min(maxX, proposed.width)), height: max(-maxY, min(maxY, proposed.height)))
    }

    private func setPlaybackRate(_ rate: Double) {
        playbackRate = rate
        if clock.isPlaying { player.rate = Float(rate) }
    }

    private func togglePlayback() {
        if clock.isPlaying {
            player.pause()
            clock.isPlaying = false
        } else {
            if clock.duration > 0 && clock.currentTime >= clock.duration - 0.15 {
                player.seek(to: .zero)
                clock.currentTime = 0
            }
            player.playImmediately(atRate: Float(playbackRate))
            clock.isPlaying = true
        }
    }

    private func applySeekCommand(_ cmd: VideoSeekCommand) {
        let clamped = clock.duration > 0 ? min(clock.duration, max(0, cmd.targetSeconds)) : max(0, cmd.targetSeconds)
        clock.currentTime = clamped
        playbackSync.update(assetId: assetId, currentSeconds: clamped, durationSeconds: clock.duration, isPlaying: cmd.autoPlay || clock.isPlaying)
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero)
        if cmd.autoPlay && !clock.isPlaying { player.playImmediately(atRate: Float(playbackRate)); clock.isPlaying = true }
    }

    private func skip(by seconds: Double) {
        guard clock.duration > 0 else { return }
        let target = max(0, min(clock.duration, clock.currentTime + seconds))
        clock.currentTime = target; player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    private func seekToMilliseconds(_ ms: Int, autoPlay: Bool) {
        let rawSec = max(0, Double(ms) / 1000.0)
        let target = clock.duration > 0 ? min(clock.duration, rawSec) : rawSec
        clock.currentTime = target
        playbackSync.update(assetId: assetId, currentSeconds: target, durationSeconds: clock.duration, isPlaying: autoPlay || clock.isPlaying)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 1000), toleranceBefore: .zero, toleranceAfter: .zero)
        if autoPlay && !clock.isPlaying {
            player.playImmediately(atRate: Float(playbackRate))
            clock.isPlaying = true
        }
    }

    private func observePlayerState() async {
        isVideoReady = false
        volume = Double(player.volume)
        isMuted = player.isMuted
        clock.onTick = { [playbackSync, assetId] cur, dur, playing in
            playbackSync.update(assetId: assetId, currentSeconds: cur, durationSeconds: dur, isPlaying: playing)
        }
        clock.attach(to: player)
        if let item = player.currentItem, let loaded = try? await item.asset.load(.duration), loaded.isNumeric {
            clock.duration = max(0, CMTimeGetSeconds(loaded))
        }
        guard !Task.isCancelled else { clock.detach(); return }
        isVideoReady = true
        if let cmd = pendingSeekCommand, cmd.assetId == assetId {
            pendingSeekCommand = nil; applySeekCommand(cmd)
        }
    }
}
