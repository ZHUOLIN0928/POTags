import SwiftUI
import AVKit
import AVFoundation
import VisionKit
import POTagsCore

/// 120Hz 全出血大图媒体画布：
/// - 独立 GPU 合成图像层 + 1:1 零延迟双指橡皮筋缩放 + 放大态精准几何边界平移；
/// - 消除单双击 300ms 互等延迟：未放大时单击 0ms 瞬切沉浸模式；支持 ⌘+/⌘-/⌘0 快捷键缩放。
struct LightboxMediaStage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let asset: AssetSummary
    let displayedImage: CGImage?
    let videoPlayer: AVPlayer?
    let livePlayer: AVPlayer?
    let isPlayingLivePhoto: Bool
    let isImmersive: Bool
    let isSensitiveProtected: Bool
    let liveTextAnalysis: ImageAnalysis?
    @Binding var isLiveTextHighlighted: Bool
    let searchMatch: AssetSearchMatch?
    let isSearchHighlightVisible: Bool
    let onToggleSearchHighlight: () -> Void
    let zoomCommand: LightboxZoomCommand
    let videoTimeline: VideoTimelinePresentation?
    let videoSearchJumps: [VideoSearchMatchedSegment]
    let videoPlaybackSync: VideoPlaybackSyncState
    let videoSeekCommand: VideoSeekCommand
    let takeVideoSeek: (VideoSeekCommand) -> VideoSeekCommand?
    let onZoomStateChange: (CGFloat, Bool) -> Void
    let onSingleTap: () -> Void

    @ViewState private var baseZoomScale: CGFloat = 1.0
    @ViewState private var pinchFactor: CGFloat = 1.0
    @ViewState private var isPinching: Bool = false
    @ViewState private var baseOffset: CGSize = .zero
    @ViewState private var dragDelta: CGSize = .zero
    @ViewState private var stageSize: CGSize = CGSize(width: 1000, height: 700)
    @ViewState private var isLiveTextLocked: Bool = false
    @ViewState private var lastReportedZoom: CGFloat = 1.0
    @ViewState private var lastReportedPinching: Bool = false

    private var effectiveZoom: CGFloat {
        let raw = baseZoomScale * pinchFactor
        if isPinching {
            // Subtle rubber-banding at limits during active pinch
            return max(0.92, min(8.6, raw))
        }
        return max(1.0, min(8.0, raw))
    }

    private var isZoomedIn: Bool {
        effectiveZoom > 1.02
    }

    private var effectiveOffset: CGSize {
        guard effectiveZoom > 1.01 else { return .zero }
        return CGSize(
            width: baseOffset.width + dragDelta.width,
            height: baseOffset.height + dragDelta.height
        )
    }

    var body: some View {
        Group {
            if asset.mediaKind == .video, let videoPlayer {
                LightboxVideoPlayerView(
                    player: videoPlayer,
                    assetId: asset.assetId,
                    posterImage: displayedImage,
                    isImmersive: isImmersive,
                    isSensitiveProtected: isSensitiveProtected,
                    timeline: videoTimeline,
                    searchJumps: videoSearchJumps,
                    playbackSync: videoPlaybackSync,
                    seekCommand: videoSeekCommand,
                    takeVideoSeek: takeVideoSeek,
                    onZoomStateChange: onZoomStateChange,
                    onTapCanvas: onSingleTap
                )
            } else if let img = displayedImage {
                let useImmersivePortal = isImmersive && asset.mediaKind != .video && !isPlayingLivePhoto && !isZoomedIn && !isLiveTextLocked
                let showLiveTextLayer = !useImmersivePortal && liveTextAnalysis != nil && !isPlayingLivePhoto && !isPinching && !isZoomedIn
                ZStack {
                    if useImmersivePortal {
                        // Continuous C-infinity native Metal optical portal (still photos in immersive mode only)
                        ImmersiveBorderlessPortalView(assetId: asset.assetId, cgImage: img)
                            .blur(radius: isSensitiveProtected ? 34 : 0)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .transition(.opacity)
                    } else {
                        // 常驻纯 GPU Image 承载层：双击 1× ↔ 2.5× 与双指捏合始终连续插值，绝不因切换视图身份导致跳变
                        Image(decorative: img, scale: 1.0)
                            .resizable()
                            .scaledToFit()
                            .blur(radius: isSensitiveProtected ? 34 : 0)
                            .scaleEffect(effectiveZoom)
                            .offset(effectiveOffset)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if let analysis = liveTextAnalysis {
                            NativeVisionKitLiveTextView(
                                cgImage: img,
                                analysis: analysis,
                                isTextHighlighted: $isLiveTextHighlighted,
                                onLockPhotoChanged: { locked in
                                    isLiveTextLocked = locked
                                }
                            )
                            .blur(radius: isSensitiveProtected ? 34 : 0)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .opacity(showLiveTextLayer ? 1 : 0)
                            .allowsHitTesting(showLiveTextLayer)
                        }
                    }

                    // Apple Photos 风格搜索命中黄色高亮层（GeometryReader 自适应尺寸，绝不反向撑爆父容器）
                    if !useImmersivePortal,
                       isSearchHighlightVisible,
                       let match = searchMatch,
                       (!match.matchedTextBlocks.isEmpty || !match.matchedFaces.isEmpty || !match.matchedObjects.isEmpty),
                       !isPlayingLivePhoto {
                        SearchHighlightOverlayView(
                            imagePixelSize: CGSize(width: max(1, img.width), height: max(1, img.height)),
                            match: match
                        )
                        .scaleEffect(effectiveZoom)
                        .offset(effectiveOffset)
                    }

                    // Live Photo 视频层严格置于 drawingGroup 之外，彻底杜绝 SwiftUI 渲染黄底红禁行标
                    if isPlayingLivePhoto, let livePlayer {
                        LivePhotoVideoLayerView(player: livePlayer)
                            .aspectRatio(
                                CGSize(width: max(1, img.width), height: max(1, img.height)),
                                contentMode: .fit
                            )
                            .blur(radius: isSensitiveProtected ? 34 : 0)
                            .scaleEffect(effectiveZoom)
                            .offset(effectiveOffset)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }

                    // 底部居中搜索命中黄色提示胶囊（可点击显隐高亮框）
                    if let match = searchMatch, match.hasVisualHighlights, !isImmersive && !isZoomedIn {
                        VStack {
                            Spacer()
                            SearchHighlightStatusPill(
                                match: match,
                                isVisible: isSearchHighlightVisible,
                                onToggle: onToggleSearchHighlight
                            )
                            .padding(.bottom, 24)
                        }
                        .transition(.opacity)
                    }

                    if !asset.isOnline && !isImmersive && !isZoomedIn {
                        VStack {
                            Spacer()
                            HStack(spacing: 6) {
                                Image(systemName: "externaldrive.badge.minus")
                                    .font(POTagsTheme.iconSmall)
                                Text("原片离线")
                                    .font(POTagsTheme.fontFootnoteMedium)
                            }
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule(style: .continuous).fill(Color.black.opacity(0.62)))
                            .padding(.bottom, 18)
                        }
                        .allowsHitTesting(false)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .contentShape(Rectangle())
                .gesture(isLiveTextLocked ? nil : magnifyGesture)
                .simultaneousGesture((isZoomedIn && !isLiveTextLocked) ? panGesture : nil)
                .onTapGesture(count: 2) {
                    if !isLiveTextLocked { toggleDoubleClickZoom() }
                }
                .onTapGesture(count: 1) {
                    if !isZoomedIn && !isLiveTextLocked {
                        onSingleTap()
                    }
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    if size.width > 100 && size.height > 100,
                       abs(size.width - stageSize.width) > 1 || abs(size.height - stageSize.height) > 1 {
                        stageSize = size
                    }
                }
            } else {
                POTagsEmptyStateView(
                    symbol: !asset.isOnline ? "externaldrive.badge.minus" : asset.mediaKind.systemSymbol,
                    title: asset.primaryFilename,
                    subtitle: !asset.isOnline ? "存储卷离线" : "正在加载..."
                )
                .onTapGesture(perform: onSingleTap)
            }
        }
        .onChange(of: asset.assetId) { _, _ in
            isLiveTextLocked = false
        }
        .onChange(of: isLiveTextHighlighted) { _, highlighted in
            isLiveTextLocked = highlighted
        }
        .onChange(of: zoomCommand) { _, cmd in
            guard cmd.nonce > 0 else { return }
            applyZoomCommand(cmd.action)
        }
    }

    private func reportZoomState(_ zoom: CGFloat, pinching: Bool, force: Bool = false) {
        guard force || pinching != lastReportedPinching || abs(zoom - lastReportedZoom) >= 0.06 else { return }
        lastReportedZoom = zoom
        lastReportedPinching = pinching
        onZoomStateChange(zoom, pinching)
    }

    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                isPinching = true
                pinchFactor = value.magnification
                reportZoomState(effectiveZoom, pinching: true)
            }
            .onEnded { value in
                let finalZoom = max(1.0, min(8.0, baseZoomScale * value.magnification))
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    isPinching = false
                    if finalZoom < 1.12 {
                        baseZoomScale = 1.0
                        baseOffset = .zero
                    } else {
                        baseZoomScale = finalZoom
                        baseOffset = clampedOffset(baseOffset, for: finalZoom)
                    }
                    pinchFactor = 1.0
                    dragDelta = .zero
                }
                reportZoomState(finalZoom < 1.12 ? 1.0 : finalZoom, pinching: false, force: true)
            }
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard effectiveZoom > 1.01 else { return }
                dragDelta = value.translation
            }
            .onEnded { value in
                guard effectiveZoom > 1.01 else {
                    dragDelta = .zero
                    return
                }
                let nextOffset = clampedOffset(
                    CGSize(width: baseOffset.width + value.translation.width, height: baseOffset.height + value.translation.height),
                    for: effectiveZoom
                )
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    baseOffset = nextOffset
                    dragDelta = .zero
                }
            }
    }

    private var fittedImageSize: CGSize {
        guard let img = displayedImage, img.width > 0, img.height > 0, stageSize.width > 0, stageSize.height > 0 else {
            return stageSize
        }
        let scale = min(stageSize.width / CGFloat(img.width), stageSize.height / CGFloat(img.height))
        return CGSize(width: CGFloat(img.width) * scale, height: CGFloat(img.height) * scale)
    }

    private func clampedOffset(_ proposed: CGSize, for zoom: CGFloat) -> CGSize {
        let fitted = fittedImageSize
        let maxX = max(0, (fitted.width * zoom - stageSize.width) * 0.5)
        let maxY = max(0, (fitted.height * zoom - stageSize.height) * 0.5)
        return CGSize(
            width: max(-maxX, min(maxX, proposed.width)),
            height: max(-maxY, min(maxY, proposed.height))
        )
    }

    private func applyZoomCommand(_ action: LightboxZoomAction) {
        let target: CGFloat
        let animate: Bool
        switch action {
        case .zoomIn:
            target = min(8.0, baseZoomScale * 1.45)
            animate = true
        case .zoomOut:
            let reduced = baseZoomScale / 1.45
            target = reduced < 1.12 ? 1.0 : reduced
            animate = true
        case .setScale(let requested):
            target = requested < 1.06 ? 1.0 : max(1.0, min(8.0, requested))
            animate = false
        case .reset:
            target = 1.0
            animate = true
        }
        let applyUpdate = {
            baseZoomScale = target
            pinchFactor = 1.0
            isPinching = false
            dragDelta = .zero
            baseOffset = target <= 1.01 ? .zero : clampedOffset(baseOffset, for: target)
        }
        if animate {
            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                applyUpdate()
            }
        } else {
            applyUpdate()
        }
        reportZoomState(target, pinching: false, force: true)
    }

    private func resetZoom() {
        applyZoomCommand(.reset)
    }

    private func toggleDoubleClickZoom() {
        let target: CGFloat = isZoomedIn ? 1.0 : 2.5
        withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
            baseZoomScale = target
            pinchFactor = 1.0
            isPinching = false
            dragDelta = .zero
            baseOffset = .zero
        }
        reportZoomState(target, pinching: false, force: true)
    }
}

/// 纯 AVPlayerLayer 承载实况照片视频（透明背景、无控件干扰、零 Metal drawingGroup 冲突）
private struct LivePhotoVideoLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerLayerHostView {
        let view = PlayerLayerHostView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ nsView: PlayerLayerHostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }

    final class PlayerLayerHostView: NSView {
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

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }
}
