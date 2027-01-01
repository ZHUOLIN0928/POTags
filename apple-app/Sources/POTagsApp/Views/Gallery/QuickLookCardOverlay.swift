import SwiftUI
import AppKit
import CoreGraphics
import POTagsCore

/// Pure media-only QuickLook overlay: expands directly from the live AppKit grid-cell rect (4pt corners)
/// into a centered full-aspect rounded card (18pt corners) with zero downward drift on collapse.
struct QuickLookCardOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let heroState: HeroTransitionState
    let asset: AssetSummary
    let isExpanded: Bool
    let isPlaybackActive: Bool
    let onDismiss: () -> Void
    let onOpenDetail: (String) -> Void

    @ViewState private var previewImage: CGImage?
    @ViewState private var loadedAssetId: String = ""
    @ViewState private var resolvedVideoPath: String?
    @ViewState private var zoomScale: CGFloat = 1.0
    @ViewState private var pinchScale: CGFloat = 1.0
    @ViewState private var panOffset: CGSize = .zero
    @ViewState private var dragOffset: CGSize = .zero
    @ViewState private var isHoveringCard: Bool = false
    @ViewState private var overlayAnchorView: NSView?
    @ViewState private var liveOriginRect: CGRect?

    private var effectiveZoom: CGFloat { max(1.0, min(6.0, zoomScale * pinchScale)) }
    private var isZoomedIn: Bool { effectiveZoom > 1.01 }
    private var effectivePan: CGSize {
        isZoomedIn ? CGSize(width: panOffset.width + dragOffset.width, height: panOffset.height + dragOffset.height) : .zero
    }

    private var activeDetail: AssetsDetailResult? { store.selectionState.validDetail(for: asset.assetId) }
    private var isSensitiveProtected: Bool { store.isSensitiveContentProtected(for: asset, detail: activeDetail) }

    private func resolvedAspectRatio(fastImg: CGImage?) -> CGFloat {
        if let img = (loadedAssetId == asset.assetId ? previewImage : nil) ?? fastImg, img.height > 0 {
            return max(0.42, min(2.25, CGFloat(img.width) / CGFloat(img.height)))
        }
        if let w = asset.width, let h = asset.height, w > 0, h > 0 {
            return max(0.42, min(2.25, CGFloat(w) / CGFloat(h)))
        }
        return 1.33
    }

    private func resolveOriginRect(geo: GeometryProxy) -> CGRect? {
        if let overlayAnchorView,
           let exact = heroState.liveOriginRect(for: asset.assetId, relativeTo: overlayAnchorView) {
            return exact
        }
        if let liveOriginRect, liveOriginRect.width > 12, liveOriginRect.height > 12 {
            return liveOriginRect
        }
        if let fallback = heroState.originFrame(for: asset.assetId) {
            let rootFrame = geo.frame(in: .named("potagsWindowRoot"))
            let adjusted = fallback.offsetBy(dx: -rootFrame.origin.x, dy: -rootFrame.origin.y)
            if adjusted.width > 12, adjusted.height > 12 { return adjusted }
        }
        return nil
    }

    var body: some View {
        let fastImg = cachedFastImage()
        GeometryReader { geo in
            let maxMediaWidth = max(320, min(geo.size.width * 0.84, 1120))
            let maxCardHeight = max(360, min(geo.size.height * 0.84, 820))
            let aspect = resolvedAspectRatio(fastImg: fastImg)
            let fitWidth = min(maxMediaWidth, maxCardHeight * aspect)
            let fitHeight = min(maxCardHeight, fitWidth / aspect)
            let mediaWidth = floor(max(220, fitWidth))
            let cardHeight = floor(max(220, fitHeight))

            let localOrigin = resolveOriginRect(geo: geo)
            let hasOrigin = localOrigin != nil && !reduceMotion
            let targetOriginX = floor((geo.size.width - mediaWidth) * 0.5)
            let targetOriginY = floor((geo.size.height - cardHeight) * 0.5)

            let activeWidth = (isExpanded || !hasOrigin) ? mediaWidth : localOrigin!.width
            let activeHeight = (isExpanded || !hasOrigin) ? cardHeight : localOrigin!.height
            let activeOriginX = (isExpanded || !hasOrigin) ? targetOriginX : localOrigin!.minX
            let activeOriginY = (isExpanded || !hasOrigin) ? targetOriginY : localOrigin!.minY
            let activeCornerRadius: CGFloat = (isExpanded || !hasOrigin) ? 18 : 4

            ZStack(alignment: .topLeading) {
                QuickLookOverlayAnchorView { nsView in
                    if overlayAnchorView !== nsView {
                        overlayAnchorView = nsView
                    }
                    if let exact = heroState.liveOriginRect(for: asset.assetId, relativeTo: nsView) {
                        liveOriginRect = exact
                    }
                }
                .allowsHitTesting(false)

                mediaPane(width: activeWidth, height: activeHeight, fastImg: fastImg)
                    .frame(width: activeWidth, height: activeHeight)
                    .clipShape(RoundedRectangle(cornerRadius: activeCornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: activeCornerRadius, style: .continuous)
                            .strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 0.8)
                            .opacity(isExpanded ? 1 : 0)
                    )
                    .shadow(
                        color: Color.black.opacity(isExpanded ? (colorScheme == .dark ? 0.44 : 0.20) : 0.0),
                        radius: isExpanded ? 24 : 0,
                        x: 0,
                        y: isExpanded ? 10 : 0
                    )
                    .scaleEffect(hasOrigin ? 1.0 : (isExpanded ? 1.0 : 0.92))
                    .opacity(hasOrigin ? 1.0 : (isExpanded ? 1.0 : 0.0))
                    .offset(x: activeOriginX, y: activeOriginY)
                    .contentShape(RoundedRectangle(cornerRadius: activeCornerRadius, style: .continuous))
                    .onHover { hovering in
                        withAnimation(POTagsTheme.motion(POTagsTheme.springQuickFade, reduceMotion: reduceMotion)) {
                            isHoveringCard = hovering
                        }
                    }
                    .onTapGesture {}
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .ignoresSafeArea()
        .onChange(of: asset.assetId) { _, _ in
            resetZoom()
            refreshLiveOrigin()
        }
        .onChange(of: isExpanded) { _, expanded in
            if !expanded {
                resetZoom()
                refreshLiveOrigin()
            }
        }
        .task(id: asset.assetId) { await loadPreview() }
    }

    private func refreshLiveOrigin() {
        guard let overlayAnchorView else { return }
        if let exact = heroState.liveOriginRect(for: asset.assetId, relativeTo: overlayAnchorView) {
            liveOriginRect = exact
        }
    }

    private func mediaPane(width: CGFloat, height: CGFloat, fastImg: CGImage?) -> some View {
        let bounds = CGSize(width: width, height: height)
        let displayedImg = (loadedAssetId == asset.assetId ? previewImage : nil) ?? fastImg
        let canZoom = isExpanded && !isSensitiveProtected
        return ZStack {
            Color(hex: 0x0F0F11)

            Group {
                if asset.mediaKind == .video, let videoPath = resolvedVideoPath ?? store.fastPreviewPath(for: asset.assetId), asset.isOnline {
                    QuickLookInlineVideoPlayer(filePath: videoPath, isSensitiveProtected: isSensitiveProtected, isPlaybackActive: isPlaybackActive)
                        .frame(width: width, height: height)
                } else if let img = displayedImg {
                    Image(decorative: img, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: isSensitiveProtected ? 28 : 0)
                        .frame(width: width, height: height)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: asset.isOnline ? asset.mediaKind.systemSymbol : "externaldrive.badge.minus")
                            .font(POTagsTheme.iconEmpty).foregroundStyle(Color.white.opacity(0.45))
                        Text(asset.isOnline ? "正在加载预览..." : "存储卷离线")
                            .font(POTagsTheme.fontFootnote).foregroundStyle(Color.white.opacity(0.55))
                    }
                }
            }
            .scaleEffect(effectiveZoom)
            .offset(effectivePan)

            if isSensitiveProtected {
                VStack(spacing: 6) {
                    Image(systemName: "eye.slash.fill").font(POTagsTheme.iconLarge)
                    Text("已开启敏感内容模糊保护").font(POTagsTheme.fontFootnoteMedium)
                }
                .foregroundStyle(Color.white.opacity(0.92))
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Capsule(style: .continuous).fill(Color.black.opacity(0.52)))
            } else if asset.mediaKind == .livePhoto {
                VStack {
                    HStack {
                        HStack(spacing: 4) {
                            Image(systemName: "livephoto").font(POTagsTheme.iconMicro)
                            Text("实况").font(POTagsTheme.fontMicro)
                        }
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule(style: .continuous).fill(Color.black.opacity(0.52)))
                        Spacer()
                    }
                    Spacer()
                }
                .padding(14).allowsHitTesting(false)
            }

            if isExpanded && isHoveringCard {
                VStack {
                    HStack(spacing: 8) {
                        Spacer()
                        Button { onOpenDetail(asset.assetId) } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(POTagsTheme.iconSmall)
                        }
                        .buttonStyle(FloatingGlassControlButtonStyle(isCircle: true, size: 32))
                        .help("进入大图详情 (Return)")

                        Button(action: onDismiss) {
                            Image(systemName: "xmark")
                                .font(POTagsTheme.iconSmall)
                        }
                        .buttonStyle(FloatingGlassControlButtonStyle(isCircle: true, size: 32))
                        .help("关闭预览 (Space / Esc)")
                    }
                    Spacer()
                }
                .padding(12)
                .transition(.opacity)
            }

            if canZoom && effectiveZoom > 1.02 {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) { resetZoom() }
                        } label: {
                            Text(String(format: "%.1f×", effectiveZoom))
                                .font(POTagsTheme.fontMicro).monospacedDigit()
                                .padding(.horizontal, 10)
                        }
                        .buttonStyle(FloatingGlassControlButtonStyle(isCircle: false, size: 28))
                        .help("还原缩放 (1.0×)")
                    }
                }
                .padding(12)
            }
        }
        .frame(width: width, height: height)
        .clipped()
        .contentShape(Rectangle())
        .gesture(canZoom ? MagnifyGesture()
            .onChanged { pinchScale = $0.magnification }
            .onEnded { value in
                let finalZoom = max(1.0, min(6.0, zoomScale * value.magnification))
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    zoomScale = finalZoom < 1.06 ? 1.0 : finalZoom
                    panOffset = finalZoom < 1.06 ? .zero : clampedPan(panOffset, zoom: finalZoom, bounds: bounds)
                    pinchScale = 1.0; dragOffset = .zero
                }
            } : nil)
        .simultaneousGesture(canZoom && isZoomedIn ? DragGesture(minimumDistance: 2)
            .onChanged { dragOffset = $0.translation }
            .onEnded { value in
                let next = clampedPan(
                    CGSize(width: panOffset.width + value.translation.width, height: panOffset.height + value.translation.height),
                    zoom: effectiveZoom,
                    bounds: bounds
                )
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    panOffset = next; dragOffset = .zero
                }
            } : nil)
        .onTapGesture(count: 2) {
            guard canZoom else { return }
            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                if isZoomedIn { resetZoom() } else { zoomScale = 2.2; pinchScale = 1.0; panOffset = .zero; dragOffset = .zero }
            }
        }
    }

    private func resetZoom() {
        zoomScale = 1.0; pinchScale = 1.0; panOffset = .zero; dragOffset = .zero
    }

    private func clampedPan(_ proposed: CGSize, zoom: CGFloat, bounds: CGSize) -> CGSize {
        let maxX = max(0, (zoom - 1.0) * bounds.width * 0.5)
        let maxY = max(0, (zoom - 1.0) * bounds.height * 0.5)
        return CGSize(width: max(-maxX, min(maxX, proposed.width)), height: max(-maxY, min(maxY, proposed.height)))
    }

    private func cachedFastImage() -> CGImage? {
        guard let path = store.fastPreviewPath(for: asset.assetId) else { return nil }
        return ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: 1600, fallbackPixelSize: 512)
            ?? ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: 512, fallbackPixelSize: 360)
    }

    private func loadPreview() async {
        let targetId = asset.assetId
        loadedAssetId = targetId
        resolvedVideoPath = asset.mediaKind == .video ? store.fastPreviewPath(for: targetId) : nil
        previewImage = cachedFastImage()
        let path = await store.resolveLocalFilePath(for: targetId)
        guard !Task.isCancelled, asset.assetId == targetId else { return }
        if let path {
            if asset.mediaKind == .video { resolvedVideoPath = path }
            else if let hi = await ThumbnailCache.shared.thumbnail(for: path, mediaKind: asset.mediaKind, maxPixelSize: 1600, priority: .visible),
                    !Task.isCancelled, asset.assetId == targetId {
                previewImage = hi
            }
        }
    }
}

private final class QuickLookFlippedOverlayNSView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct QuickLookOverlayAnchorView: NSViewRepresentable {
    let onAttach: (NSView) -> Void

    func makeNSView(context: Context) -> QuickLookFlippedOverlayNSView {
        let view = QuickLookFlippedOverlayNSView(frame: .zero)
        Task { @MainActor in onAttach(view) }
        return view
    }

    func updateNSView(_ nsView: QuickLookFlippedOverlayNSView, context: Context) {
        Task { @MainActor in onAttach(nsView) }
    }
}
