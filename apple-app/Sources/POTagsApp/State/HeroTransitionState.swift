import SwiftUI
import AppKit
import CoreGraphics
import POTagsCore

/// Isolated scroll-activity state used to suppress subtle hover zoom while the user scrolls quickly.
/// Only hovered photo cells read `isFastScrolling`, keeping non-hovered cells completely free of invalidations.
@MainActor
@Observable
public final class GridScrollActivityState {
    public var isFastScrolling: Bool = false
    @ObservationIgnored private var resetTask: Task<Void, Never>?

    public init() {}

    public func markScrollActivity(debounceMilliseconds: Int = 180) {
        if !isFastScrolling {
            isFastScrolling = true
        }
        scheduleReset(afterMilliseconds: debounceMilliseconds)
    }

    public func scheduleReset(afterMilliseconds: Int = 180) {
        let clamped = debounceMillisecondsClamped(afterMilliseconds)
        resetTask?.cancel()
        resetTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(clamped))
            guard let self, !Task.isCancelled else { return }
            self.isFastScrolling = false
        }
    }

    public func resetImmediately() {
        resetTask?.cancel()
        resetTask = nil
        if isFastScrolling {
            isFastScrolling = false
        }
    }

    private func debounceMillisecondsClamped(_ ms: Int) -> Int {
        max(60, min(600, ms))
    }
}

/// Isolated sub-store coordinating QuickLook card visibility and in-place hero transitions
/// between gallery cells and the app-filled Lightbox detail stage.
@MainActor
@Observable
public final class HeroTransitionState {
    public enum Phase: Equatable, Sendable {
        case idle
        case expanding
        case collapsing
    }

    // MARK: - QuickLook Overlay State
    public var quickLookAssetId: String?
    /// Asset currently presented/animating in QuickLook so its originating grid cell stays lifted off (`opacity 0`).
    public var quickLookPresentedAssetId: String?

    // MARK: - Hero Expand / Collapse State
    public var phase: Phase = .idle
    public var activeAssetId: String?
    public var originRect: CGRect?
    public var targetRect: CGRect?
    public var heroImage: CGImage?
    public var progress: CGFloat = 0
    public var overlayOpacity: Double = 1.0
    public var lightboxOpacity: Double = 1.0
    public var detailContentRect: CGRect = .zero
    public var windowBounds: CGRect = .zero

    private final class WeakNSViewBox {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }

    /// Non-observed cell frames in `"potagsWindowRoot"` coordinate space (fallback when no live NSView anchor).
    @ObservationIgnored private var cellFrames: [String: CGRect] = [:]
    /// Live AppKit view anchors for hovered/selected/active cells so coordinate lookup is 0.0px exact across scroll & safe areas.
    @ObservationIgnored private var cellAnchors: [String: WeakNSViewBox] = [:]
    /// Currently hovered grid cell assetId for hover-to-peek Spacebar QuickLook (non-observed: zero redraw overhead).
    @ObservationIgnored public var hoveredAssetId: String? = nil
    @ObservationIgnored private var transitionTask: Task<Void, Never>?
    @ObservationIgnored private var transitionToken: Int = 0

    public init() {}

    public var isAnimating: Bool {
        phase != .idle
    }

    /// Grid cell currently lifted off its slot by either a Hero flight or QuickLook card.
    public var hiddenSourceAssetId: String? {
        if phase != .idle, let activeAssetId {
            return activeAssetId
        }
        return quickLookPresentedAssetId
    }

    public func recordCellFrame(_ frame: CGRect, for assetId: String) {
        guard frame.width > 12, frame.height > 12 else { return }
        cellFrames[assetId] = frame
    }

    public func registerCellAnchor(_ view: NSView, for assetId: String) {
        cellAnchors[assetId] = WeakNSViewBox(view)
    }

    public func unregisterCellAnchor(_ view: NSView, for assetId: String) {
        if cellAnchors[assetId]?.view === view {
            cellAnchors.removeValue(forKey: assetId)
        }
    }

    /// Live pixel-exact cell rect converted directly into `overlayView`'s flipped coordinate space via AppKit.
    /// Eliminates scroll staleness, titlebar safe-area drift, and sidebar offset mismatch completely.
    public func liveOriginRect(for assetId: String, relativeTo overlayView: NSView) -> CGRect? {
        guard let cellView = cellAnchors[assetId]?.view,
              let cellWindow = cellView.window,
              let overlayWindow = overlayView.window,
              cellWindow === overlayWindow,
              cellView.bounds.width > 12,
              cellView.bounds.height > 12 else {
            return nil
        }
        let converted = cellView.convert(cellView.bounds, to: overlayView)
        guard converted.width > 12, converted.height > 12 else { return nil }
        let overlayBounds = overlayView.bounds
        guard overlayBounds.width > 100, overlayBounds.height > 100,
              converted.intersects(overlayBounds) else {
            return nil
        }
        return converted
    }

    public func removeCellFrame(for assetId: String) {
        if assetId == activeAssetId || assetId == quickLookAssetId || assetId == quickLookPresentedAssetId {
            return
        }
        cellFrames.removeValue(forKey: assetId)
        if cellAnchors[assetId]?.view == nil {
            cellAnchors.removeValue(forKey: assetId)
        }
    }

    public func originFrame(for assetId: String) -> CGRect? {
        guard let rect = cellFrames[assetId], rect.width > 12, rect.height > 12 else { return nil }
        if windowBounds.width > 100 && windowBounds.height > 100 && !rect.intersects(windowBounds) {
            return nil
        }
        return rect
    }

    public func openQuickLook(assetId: String, store: AppStore) {
        guard store.assetIndexById[assetId] != nil else {
            quickLookAssetId = nil
            return
        }
        quickLookAssetId = assetId
        store.recordFeatureUsage(.quickLookOpen)
    }

    public func closeQuickLook() {
        quickLookAssetId = nil
    }

    public func openLightboxWithHero(
        assetId: String,
        store: AppStore,
        reduceMotion: Bool
    ) {
        closeQuickLook()
        quickLookPresentedAssetId = nil
        guard store.assetIndexById[assetId] != nil else { return }

        guard !reduceMotion,
              let startRect = originFrame(for: assetId),
              detailContentRect.width > 120,
              detailContentRect.height > 120,
              let cachedImg = cachedImage(for: assetId, store: store) else {
            cancelTransition()
            store.openLightbox(assetId: assetId)
            return
        }

        transitionTask?.cancel()
        transitionToken &+= 1
        let token = transitionToken

        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            activeAssetId = assetId
            originRect = startRect
            targetRect = detailContentRect
            heroImage = cachedImg
            progress = 0
            overlayOpacity = 1.0
            lightboxOpacity = 0.0
            phase = .expanding
        }

        store.openLightbox(assetId: assetId, animated: false)

        // Yield one frame so SwiftUI commits progress = 0 before starting the spring expansion.
        transitionTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, self.transitionToken == token else { return }
            withAnimation(POTagsTheme.springEmerge) {
                self.progress = 1
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, self.transitionToken == token else { return }
            // Reveal Lightbox cleanly behind the opaque Hero overlay, then crossfade the overlay away (zero pop).
            var revealInstant = Transaction()
            revealInstant.disablesAnimations = true
            withTransaction(revealInstant) {
                self.lightboxOpacity = 1.0
            }
            await Task.yield()
            guard !Task.isCancelled, self.transitionToken == token else { return }
            withAnimation(.easeOut(duration: 0.12)) {
                self.overlayOpacity = 0.0
            }
            try? await Task.sleep(for: .milliseconds(130))
            guard !Task.isCancelled, self.transitionToken == token else { return }
            self.finishTransitionInstant()
        }
    }

    public func closeLightboxWithHero(
        store: AppStore,
        reduceMotion: Bool
    ) {
        guard let assetId = store.lightboxAssetId else {
            store.closeLightbox()
            return
        }

        guard !reduceMotion,
              !store.isSystemFullScreen,
              !store.isImmersivePreview,
              let endRect = originFrame(for: assetId),
              detailContentRect.width > 120,
              detailContentRect.height > 120,
              let cachedImg = cachedImage(for: assetId, store: store) else {
            cancelTransition()
            store.closeLightbox()
            return
        }

        transitionTask?.cancel()
        transitionToken &+= 1
        let token = transitionToken

        // Mount opaque Hero overlay at progress = 1 covering Lightbox BEFORE closing Lightbox (zero blink).
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) {
            activeAssetId = assetId
            originRect = endRect
            targetRect = detailContentRect
            heroImage = cachedImg
            progress = 1
            overlayOpacity = 1.0
            lightboxOpacity = 1.0
            phase = .collapsing
        }

        transitionTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled, self.transitionToken == token else { return }
            var hideLightbox = Transaction()
            hideLightbox.disablesAnimations = true
            withTransaction(hideLightbox) {
                self.lightboxOpacity = 0.0
            }
            store.closeLightbox(animated: false)
            withAnimation(POTagsTheme.springRecede) {
                self.progress = 0
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, self.transitionToken == token else { return }
            self.finishTransitionInstant()
        }
    }

    public func cancelTransition() {
        transitionTask?.cancel()
        transitionTask = nil
        transitionToken &+= 1
        finishTransitionInstant()
    }

    private func finishTransitionInstant() {
        var finishInstant = Transaction()
        finishInstant.disablesAnimations = true
        withTransaction(finishInstant) {
            phase = .idle
            activeAssetId = nil
            heroImage = nil
            originRect = nil
            targetRect = nil
            progress = 0
            overlayOpacity = 1.0
            lightboxOpacity = 1.0
        }
    }

    private func cachedImage(for assetId: String, store: AppStore) -> CGImage? {
        guard let path = store.fastPreviewPath(for: assetId) else {
            return nil
        }
        let bucket = store.thumbnailBucketPixelSize
        return ThumbnailCache.shared.cachedMemoryImage(
            for: path,
            maxPixelSize: store.preferences.lightboxQuality.maxPixelSize,
            fallbackPixelSize: max(512, bucket)
        ) ?? ThumbnailCache.shared.cachedMemoryImage(
            for: path,
            maxPixelSize: bucket,
            fallbackPixelSize: 360
        )
    }
}
