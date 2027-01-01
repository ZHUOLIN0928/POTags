import SwiftUI
import AppKit
import AVFoundation
import VisionKit
import POTagsCore

/// 沉浸式全出血单图大图浏览：
/// - 连续胶片带（Continuous Filmstrip）并排平推切图：左图左移、右图同步紧跟左移，绝不叠层、快速连点绝不卡死；
/// - 普通大图与沉浸全屏共享同一实例，同步隐藏控件与窗口工具栏，沉浸态悬停显示右上角极简缩小键与左右翻页箭头。
public struct LightboxDetailView: View {
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Bindable var store: AppStore
    let asset: AssetSummary
    let leadingSafeInset: CGFloat
    let fixedSlideWidth: CGFloat
    let isImmersiveOverlay: Bool
    let isSystemFullScreen: Bool
    let onRequestClose: (() -> Void)?

    @ViewState var loadedAssetId: String = ""
    @ViewState var previewImage: CGImage?
    @ViewState var highResImage: CGImage?
    @ViewState var animatedPageIndex: CGFloat = 0
    @ViewState var hasInitializedPageIndex: Bool = false
    @ViewState var currentZoomScale: CGFloat = 1.0
    @ViewState var isActivelyZooming: Bool = false

    @ViewState var livePlayer: AVPlayer?
    @ViewState var videoPlayer: AVPlayer?
    @ViewState var isPlayingLivePhoto: Bool = false
    @ViewState var hasLiveVideo: Bool = false
    @ViewState var endObserver: NSObjectProtocol?
    @ViewState var isHoveringCanvas: Bool = false
    @ViewState var isHoveringTopEdge: Bool = false
    @ViewState var isHoveringBottomEdge: Bool = false
    @ViewState var stageHeight: CGFloat = 700
    @ViewState var topHoverHideTask: Task<Void, Never>?
    @ViewState var bottomHoverHideTask: Task<Void, Never>?
    @ViewState var immersivePortalEntryAssetId: String? = nil
    @ViewState var liveTextAnalysis: ImageAnalysis?
    @ViewState var liveTextCache: [String: ImageAnalysis] = [:]
    @ViewState var liveTextCacheOrder: [String] = []
    @ViewState var isLiveTextHighlighted: Bool = false
    @ViewState var activeLUT: DiscoveredLUTItem?
    @ViewState var detectedColorProfile: DetectedMediaColorProfile?
    @ViewState var isLUTEnabled: Bool = false
    @ViewState var hasManualLUTOverride: Bool = false
    @ViewState var lutRestoredImage: CGImage?
    @ViewState var activeVideoLUTComposition: AVVideoComposition?
    @ViewState var lutTask: Task<Void, Never>?

    public init(
        store: AppStore,
        asset: AssetSummary,
        leadingSafeInset: CGFloat = 0,
        fixedSlideWidth: CGFloat = 1000,
        isImmersiveOverlay: Bool = false,
        isSystemFullScreen: Bool = false,
        onRequestClose: (() -> Void)? = nil
    ) {
        self.store = store
        self.asset = asset
        self.leadingSafeInset = leadingSafeInset
        self.fixedSlideWidth = fixedSlideWidth
        self.isImmersiveOverlay = isImmersiveOverlay
        self.isSystemFullScreen = isSystemFullScreen
        self.onRequestClose = onRequestClose
    }

    var currentIndex: Int { store.assetIndexById[asset.assetId] ?? 0 }
    var targetDetailPixels: Int { store.preferences.lightboxQuality.maxPixelSize }

    private var resolvedDisplayedImage: CGImage? {
        if loadedAssetId == asset.assetId {
            if isLUTEnabled, activeLUT != nil, let restored = lutRestoredImage { return restored }
            if let img = highResImage ?? previewImage { return img }
        }
        guard let path = store.fastPreviewPath(for: asset.assetId) else { return nil }
        return ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: targetDetailPixels, fallbackPixelSize: 512)
            ?? ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: 360)
    }

    private var shouldHideChromeForZoom: Bool {
        isActivelyZooming || (store.preferences.hideChromeOnZoom && currentZoomScale > 1.05)
    }

    private var showChrome: Bool { !isImmersiveOverlay && !shouldHideChromeForZoom }
    private var showTopBar: Bool { !shouldHideChromeForZoom && (!isImmersiveOverlay || isHoveringTopEdge) }

    private func setTopEdgeHover(_ hovering: Bool) {
        topHoverHideTask?.cancel()
        if hovering { isHoveringTopEdge = true; return }
        topHoverHideTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(240))
            if !Task.isCancelled { isHoveringTopEdge = false }
        }
    }

    private func setBottomEdgeHover(_ hovering: Bool) {
        bottomHoverHideTask?.cancel()
        if hovering { isHoveringBottomEdge = true; return }
        bottomHoverHideTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(240))
            if !Task.isCancelled { isHoveringBottomEdge = false }
        }
    }

    private var visibleFilmstripIndices: [Int] {
        guard !store.assets.isEmpty else { return [] }
        return Array(max(0, currentIndex - 1)...min(store.assets.count - 1, currentIndex + 1))
    }

    private func cachedImageForFilmstrip(asset item: AssetSummary) -> CGImage? {
        if item.assetId == asset.assetId { return resolvedDisplayedImage }
        if let path = store.fastPreviewPath(for: item.assetId) {
            let primarySize = item.mediaKind == .video ? 512 : targetDetailPixels
            return ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: primarySize, fallbackPixelSize: 512)
                ?? ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: 360)
        }
        return nil
    }

    public var body: some View {
        let slideStride = max(600, fixedSlideWidth) + 24
        let effectivePage = hasInitializedPageIndex ? animatedPageIndex : CGFloat(currentIndex)
        let activeDetail = store.selectionState.validDetail(for: asset.assetId)
        let activeVideoTimeline = asset.mediaKind == .video
            ? VideoTimelinePresentation.parse(from: activeDetail?.signals ?? asset.signals ?? [])
            : nil
        let activeVideoJumps: [VideoSearchMatchedSegment] = (asset.mediaKind == .video && !store.searchHighlightState.activeQuery.isEmpty)
            ? asset.videoSearchJumps
            : []
        let privacyGuard = PrivacyGuardPresentation.parse(asset: asset, detail: activeDetail)
        let isSensitiveAsset = PrivacyGuardPresentation.requiresSensitiveBlur(for: asset, detail: activeDetail)
        let isSensitiveProtected = store.isSensitiveContentProtected(for: asset, detail: activeDetail)
        ZStack {
            (isImmersiveOverlay ? Color(hex: 0x0C0C0E) : POTagsTheme.canvas(for: colorScheme))
                .ignoresSafeArea()

            // Continuous Filmstrip Carousel: 整条胶片带统一刚性平推，内部槽位禁用叠放淡化，与外层 Chrome 动画 100% 隔离
            ZStack {
                ForEach(visibleFilmstripIndices, id: \.self) { idx in
                    let item = store.assets[idx]
                    Group {
                        if idx == currentIndex {
                            LightboxMediaStage(
                                asset: item,
                                displayedImage: resolvedDisplayedImage,
                                videoPlayer: loadedAssetId == item.assetId ? videoPlayer : nil,
                                livePlayer: loadedAssetId == item.assetId ? livePlayer : nil,
                                isPlayingLivePhoto: isPlayingLivePhoto,
                                isImmersive: isImmersiveOverlay,
                                shouldAnimateImmersiveEntrance: immersivePortalEntryAssetId == item.assetId,
                                isSensitiveProtected: isSensitiveProtected,
                                liveTextAnalysis: liveTextAnalysis,
                                isLiveTextHighlighted: $isLiveTextHighlighted,
                                searchMatch: store.searchHighlightState.match(for: item.assetId),
                                isSearchHighlightVisible: store.searchHighlightState.isOverlayVisible,
                                onToggleSearchHighlight: {
                                    withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                                        store.searchHighlightState.isOverlayVisible.toggle()
                                    }
                                },
                                zoomCommand: store.lightboxZoomCommand,
                                videoTimeline: activeVideoTimeline,
                                videoSearchJumps: activeVideoJumps,
                                videoPlaybackSync: store.daemonBridge.videoPlaybackSync,
                                videoSeekCommand: store.daemonBridge.videoSeekCommand,
                                takeVideoSeek: { observed in
                                    guard store.lightboxAssetId == item.assetId else { return nil }
                                    return store.daemonBridge.videoSeekCommand.consume(
                                        observed: observed, for: item.assetId, allowAutoPlay: !isSensitiveProtected
                                    )
                                },
                                onZoomStateChange: { zoom, pinching in
                                    if abs(currentZoomScale - zoom) > 0.01 { currentZoomScale = zoom }
                                    if isActivelyZooming != pinching { isActivelyZooming = pinching }
                                },
                                onSingleTap: { store.toggleImmersivePreview() }
                            )
                            .transition(.identity)
                        } else if let neighborImg = cachedImageForFilmstrip(asset: item) {
                            let neighborProtected = store.isSensitiveContentProtected(for: item, detail: nil)
                            Group {
                                if isImmersiveOverlay && item.mediaKind != .video {
                                    ImmersiveBorderlessPortalView(
                                        assetId: item.assetId, cgImage: neighborImg, insetScale: 0.88, animateEntrance: false
                                    )
                                    .blur(radius: neighborProtected ? 34 : 0)
                                } else {
                                    Image(decorative: neighborImg, scale: 1.0)
                                        .resizable()
                                        .scaledToFit()
                                        .blur(radius: neighborProtected ? 34 : 0)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .allowsHitTesting(false)
                            .transaction { $0.animation = nil }
                            .transition(.identity)
                        } else {
                            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false).transition(.identity)
                        }
                    }
                    .id(item.assetId)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .offset(x: CGFloat(idx) * slideStride)
                }
            }
            .offset(x: reduceMotion ? (-CGFloat(currentIndex) * slideStride) : (-effectivePage * slideStride))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            if isSensitiveProtected {
                SensitiveLightboxOverlay(
                    headline: privacyGuard?.protectionHeadline ?? "可能包含私密、裸露或敏感画面",
                    canMoveToVault: true,
                    canMarkSafe: privacyGuard?.suggestVault == true || isSensitiveAsset,
                    onReveal: {
                        withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                            store.vaultState.toggleSensitiveReveal(asset.assetId)
                        }
                    },
                    onMoveToVault: {
                        Task { await store.requestMoveAssetsToVault([asset.assetId]) }
                    },
                    onMarkSafe: {
                        Task { await store.markAssetsPrivacySafe([asset.assetId]) }
                    }
                )
                .zIndex(15)
            }

            // 独立 Chrome 浮层容器：将显隐动画严格局限在控件层，绝不污染底层胶片带平推
            let showZoomCapsule = asset.mediaKind != .video && !isSensitiveProtected && !isActivelyZooming
                && (currentZoomScale > 1.02 || isHoveringBottomEdge)
            ZStack {
                if showTopBar {
                    VStack {
                        LightboxTopBar(
                            store: store, asset: asset, currentIndex: currentIndex, totalCount: store.assets.count,
                            hasLiveVideo: hasLiveVideo, isPlayingLivePhoto: isPlayingLivePhoto,
                            isImmersivePreview: isImmersiveOverlay, isSystemFullScreen: isSystemFullScreen,
                            zoomScale: currentZoomScale,
                            canRehideSensitive: isSensitiveAsset && !isSensitiveProtected && store.preferences.enableSensitiveContentBlur,
                            canMarkPrivacySafe: privacyGuard?.suggestVault == true || isSensitiveAsset,
                            activeLUT: activeLUT, isLUTEnabled: isLUTEnabled, detectedColorProfile: detectedColorProfile,
                            searchMatch: store.searchHighlightState.isOverlayVisible ? store.searchHighlightState.match(for: asset.assetId) : nil,
                            onClose: {
                                stopAllPlayers()
                                if let onRequestClose { onRequestClose() } else { store.closeLightbox() }
                            },
                            onToggleImmersive: { store.toggleImmersivePreview() },
                            onToggleFullscreen: { store.toggleSystemFullscreenPreview() },
                            onResetZoom: { store.dispatchLightboxZoom(.reset) },
                            onToggleLivePhoto: { toggleLivePhotoPlayback() },
                            onToggleLUT: { toggleGlobalLUTRestoreMode() },
                            onSelectLUT: { selectManualLUT($0) },
                            onRehideSensitive: {
                                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                                    store.vaultState.toggleSensitiveReveal(asset.assetId)
                                }
                            },
                            onSpacePressed: { handleSpaceAction() }
                        )
                        .onHover { if isImmersiveOverlay { setTopEdgeHover($0) } }
                        .padding(.leading, 18 + leadingSafeInset).padding(.trailing, 18).padding(.top, 14)

                        Spacer()
                    }
                    .transition(.opacity)
                } else {
                    LightboxHiddenShortcutBridge(
                        canGoPrev: currentIndex > 0, canGoNext: currentIndex < store.assets.count - 1,
                        onEscape: { handleCloseOrExitEscape() },
                        onPrev: { performSlideNavigation(delta: -1) },
                        onNext: { performSlideNavigation(delta: 1) },
                        onSpace: handleSpaceAction
                    )
                }

                if showZoomCapsule {
                    VStack {
                        Spacer()
                        LightboxZoomCapsule(
                            zoomScale: currentZoomScale,
                            onSetScale: { store.dispatchLightboxZoom(.setScale($0)) },
                            onZoomOut: { store.dispatchLightboxZoom(.zoomOut) },
                            onZoomIn: { store.dispatchLightboxZoom(.zoomIn) },
                            onReset: { store.dispatchLightboxZoom(.reset) }
                        )
                        .onHover { setBottomEdgeHover($0) }
                        .padding(.bottom, 22)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .bottom)))
                }

                if showChrome && isHoveringCanvas {
                    LightboxDirectionalArrows(
                        canGoPrev: currentIndex > 0, canGoNext: currentIndex < store.assets.count - 1,
                        onPrev: { performSlideNavigation(delta: -1) }, onNext: { performSlideNavigation(delta: 1) }
                    )
                    .transition(.opacity)
                }

                if liveTextAnalysis != nil && !isPlayingLivePhoto && showChrome && asset.mediaKind != .video {
                    let ocrSearchHit = store.searchHighlightState.isOverlayVisible
                        && (store.searchHighlightState.match(for: asset.assetId)?.matchedBadges.contains(.ocrText) == true)
                    LightboxLiveTextFloatingButton(isHighlighted: isLiveTextHighlighted, isOCRSearchHit: ocrSearchHit) {
                        withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                            isLiveTextHighlighted.toggle()
                        }
                    }
                    .transition(.opacity)
                }
            }
            .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: showTopBar)
            .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: showZoomCapsule)
            .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: showChrome)
            .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: isHoveringCanvas)
            .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: liveTextAnalysis != nil)
            .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: isSensitiveProtected)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            if h > 100 && abs(stageHeight - h) > 1 { stageHeight = h }
        }
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case .active(let pt):
                if !isHoveringCanvas { isHoveringCanvas = true }
                if isImmersiveOverlay { setTopEdgeHover(pt.y <= 78) }
                setBottomEdgeHover(stageHeight > 160 && pt.y >= stageHeight - 104)
            case .ended:
                isHoveringCanvas = false
                setTopEdgeHover(false)
                setBottomEdgeHover(false)
            }
        }
        .background(
            LightboxKeyboardMonitor(
                onSpace: { handleSpaceAction() }, onLeft: { performSlideNavigation(delta: -1) },
                onRight: { performSlideNavigation(delta: 1) }, onEscape: { handleCloseOrExitEscape() }
            )
            .allowsHitTesting(false)
        )
        .onAppear {
            animatedPageIndex = CGFloat(currentIndex)
            hasInitializedPageIndex = true
            immersivePortalEntryAssetId = isImmersiveOverlay ? asset.assetId : nil
        }
        .onChange(of: isImmersiveOverlay) { _, immersive in
            immersivePortalEntryAssetId = immersive ? asset.assetId : nil
            if !immersive { topHoverHideTask?.cancel(); isHoveringTopEdge = false }
        }
        .onChange(of: currentIndex) { _, nextIdx in
            immersivePortalEntryAssetId = nil
            if !hasInitializedPageIndex {
                animatedPageIndex = CGFloat(nextIdx); hasInitializedPageIndex = true
            } else {
                withAnimation(POTagsTheme.motion(POTagsTheme.springPage, reduceMotion: reduceMotion)) {
                    animatedPageIndex = CGFloat(nextIdx)
                }
            }
        }
        .onChange(of: store.preferences.enableAutoLUTRestore) { _, enabled in syncGlobalLUTRestoreMode(enabled) }
        .task(id: "\(asset.assetId)-\(asset.isOnline)-\(targetDetailPixels)") { await loadMediaForCurrentAsset() }
        .onDisappear {
            topHoverHideTask?.cancel(); bottomHoverHideTask?.cancel(); stopAllPlayers()
        }
    }

    private func handleCloseOrExitEscape() {
        if isSystemFullScreen || isImmersiveOverlay {
            handleEscapeAction()
        } else {
            stopAllPlayers()
            if let onRequestClose { onRequestClose() } else { store.closeLightbox() }
        }
    }
}
