import SwiftUI
import AppKit
import POTagsCore

/// Local NSEvent monitor for Finder-style Spacebar QuickLook (hold >= 220ms vs quick tap toggle).
/// Only intercepts when gallery is active, Lightbox is closed, no modal sheet is attached,
/// and no text field / search bar is first responder.
struct SpacebarQuickLookMonitor: NSViewRepresentable {
    let isActive: Bool
    let activeQuickLookAssetId: String?
    let targetAssetIdProvider: () -> String?
    let onOpen: (String) -> Void
    let onClose: () -> Void
    let onStepSelection: (Int) -> Void

    func makeNSView(context: Context) -> MonitorHostView {
        let view = MonitorHostView()
        sync(view)
        return view
    }

    func updateNSView(_ nsView: MonitorHostView, context: Context) {
        sync(nsView)
    }

    static func dismantleNSView(_ nsView: MonitorHostView, coordinator: ()) {
        nsView.teardown()
    }

    private func sync(_ view: MonitorHostView) {
        view.isActive = isActive
        view.activeQuickLookAssetId = activeQuickLookAssetId
        view.targetAssetIdProvider = targetAssetIdProvider
        view.onOpen = onOpen
        view.onClose = onClose
        view.onStepSelection = onStepSelection
        if (!isActive || activeQuickLookAssetId == nil) && view.stateMachine.isOpen {
            _ = view.stateMachine.dismissExternally()
        }
    }

    final class MonitorHostView: NSView {
        var isActive: Bool = false
        var activeQuickLookAssetId: String?
        var targetAssetIdProvider: (() -> String?)?
        var onOpen: ((String) -> Void)?
        var onClose: (() -> Void)?
        var onStepSelection: ((Int) -> Void)?
        var stateMachine = SpacebarQuickLookStateMachine()

        nonisolated(unsafe) private var eventMonitor: Any?
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            teardown()
            guard let window else { return }

            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                guard let self else { return event }
                return self.handleEvent(event)
            }

            let nc = NotificationCenter.default
            observers.append(
                nc.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.dismissForFocusLoss() }
                }
            )
            observers.append(
                nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.dismissForFocusLoss() }
                }
            )
        }

        private func handleEvent(_ event: NSEvent) -> NSEvent? {
            guard isActive, let win = window, event.window === win else { return event }
            if win.attachedSheet != nil { return event }
            if isTextInputFirstResponder(in: win) { return event }

            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard mods.isEmpty else { return event }

            switch event.keyCode {
            case 49: // Space
                return handleSpaceEvent(event)
            case 53: // Escape
                if event.type == .keyDown && activeQuickLookAssetId != nil {
                    _ = stateMachine.dismissExternally()
                    onClose?()
                    return nil
                }
                return event
            case 123: // Left Arrow while QuickLook is open
                if event.type == .keyDown && activeQuickLookAssetId != nil {
                    onStepSelection?(-1)
                    return nil
                }
                return event
            case 124: // Right Arrow while QuickLook is open
                if event.type == .keyDown && activeQuickLookAssetId != nil {
                    onStepSelection?(1)
                    return nil
                }
                return event
            default:
                return event
            }
        }

        private func handleSpaceEvent(_ event: NSEvent) -> NSEvent? {
            if event.type == .keyDown {
                let candidateId = activeQuickLookAssetId ?? targetAssetIdProvider?()
                guard let candidateId else { return event }
                let action = stateMachine.handleKeyDown(isRepeat: event.isARepeat, at: event.timestamp)
                switch action {
                case .openCard:
                    onOpen?(candidateId)
                    return nil
                case .closeCard:
                    onClose?()
                    return nil
                case .none:
                    return nil
                }
            } else if event.type == .keyUp {
                let action = stateMachine.handleKeyUp(at: event.timestamp)
                if action == .closeCard {
                    onClose?()
                }
                return stateMachine.isOpen || action == .closeCard ? nil : event
            }
            return event
        }

        private func isTextInputFirstResponder(in win: NSWindow) -> Bool {
            guard let responder = win.firstResponder else { return false }
            if responder is NSTextView || responder is NSTextField {
                return true
            }
            if let view = responder as? NSView, view.superview is NSTextField {
                return true
            }
            return false
        }

        private func dismissForFocusLoss() {
            if stateMachine.dismissExternally() == .closeCard || activeQuickLookAssetId != nil {
                onClose?()
            }
        }

        func teardown() {
            if let monitor = eventMonitor {
                NSEvent.removeMonitor(monitor)
                eventMonitor = nil
            }
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
        }

        deinit {
            if let monitor = eventMonitor {
                NSEvent.removeMonitor(monitor)
            }
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }
}

/// Passive NSScrollView velocity & activity observer that flips `GridScrollActivityState.isFastScrolling`
/// with a 180ms debounce so subtle grid hover zoom never flickers during rapid scrolling.
struct GridScrollActivityMonitor: NSViewRepresentable {
    let scrollActivity: GridScrollActivityState

    func makeNSView(context: Context) -> ScrollProbeView {
        let view = ScrollProbeView()
        view.scrollActivity = scrollActivity
        return view
    }

    func updateNSView(_ nsView: ScrollProbeView, context: Context) {
        nsView.scrollActivity = scrollActivity
        nsView.attachIfNeeded()
    }

    static func dismantleNSView(_ nsView: ScrollProbeView, coordinator: ()) {
        nsView.teardown()
    }

    final class ScrollProbeView: NSView {
        weak var scrollActivity: GridScrollActivityState?
        private weak var attachedClipView: NSClipView?
        private var lastOriginY: CGFloat = 0
        private var lastSampleTime: CFTimeInterval = 0
        nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachIfNeeded()
        }

        func attachIfNeeded() {
            guard window != nil, let scrollView = findTargetScrollView() else { return }
            let clipView = scrollView.contentView
            guard clipView !== attachedClipView else { return }
            teardown()
            attachedClipView = clipView
            clipView.postsBoundsChangedNotifications = true
            lastOriginY = clipView.bounds.origin.y
            lastSampleTime = CACurrentMediaTime()

            let nc = NotificationCenter.default
            observers.append(
                nc.addObserver(forName: NSView.boundsDidChangeNotification, object: clipView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.handleBoundsChanged() }
                }
            )
            observers.append(
                nc.addObserver(forName: NSScrollView.didEndLiveScrollNotification, object: scrollView, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.scrollActivity?.scheduleReset(afterMilliseconds: 180) }
                }
            )
        }

        private func handleBoundsChanged() {
            guard let clipView = attachedClipView else { return }
            let now = CACurrentMediaTime()
            let currentY = clipView.bounds.origin.y
            let dy = abs(currentY - lastOriginY)
            let dt = max(0.001, now - lastSampleTime)
            lastOriginY = currentY
            lastSampleTime = now

            let velocity = dy / CGFloat(dt)
            if velocity > 180 || dy > 16 {
                scrollActivity?.markScrollActivity(debounceMilliseconds: 180)
            }
        }

        private func findTargetScrollView() -> NSScrollView? {
            if let sv = enclosingScrollView { return sv }
            var current: NSView? = superview
            for _ in 0..<4 {
                guard let container = current else { break }
                if let sv = container as? NSScrollView { return sv }
                if let found = firstScrollView(in: container, depth: 3) { return found }
                current = container.superview
            }
            return nil
        }

        private func firstScrollView(in view: NSView, depth: Int) -> NSScrollView? {
            guard depth > 0 else { return nil }
            for sub in view.subviews {
                if let sv = sub as? NSScrollView { return sv }
                if let found = firstScrollView(in: sub, depth: depth - 1) { return found }
            }
            return nil
        }

        func teardown() {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
            attachedClipView = nil
        }

        deinit {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }
}

/// In-place Hero flying photo overlay coordinating grid cell -> app-filled detail and collapse.
struct HeroTransitionOverlayView: View {
    @Environment(\.colorScheme) private var colorScheme
    let heroState: HeroTransitionState

    var body: some View {
        if heroState.isAnimating,
           let origin = heroState.originRect,
           let target = heroState.targetRect,
           let image = heroState.heroImage {
            let t = max(0, min(1, heroState.progress))
            let cornerRadius = 4 * (1 - t)
            let fittedTargetSize = aspectFitSize(
                imageSize: CGSize(width: max(1, image.width), height: max(1, image.height)),
                in: target.size
            )
            let fittedTargetRect = CGRect(
                x: target.midX - fittedTargetSize.width * 0.5,
                y: target.midY - fittedTargetSize.height * 0.5,
                width: fittedTargetSize.width,
                height: fittedTargetSize.height
            )
            let clipRect = CGRect(
                x: origin.origin.x + (fittedTargetRect.origin.x - origin.origin.x) * t,
                y: origin.origin.y + (fittedTargetRect.origin.y - origin.origin.y) * t,
                width: origin.width + (fittedTargetRect.width - origin.width) * t,
                height: origin.height + (fittedTargetRect.height - origin.height) * t
            )

            ZStack(alignment: .topLeading) {
                POTagsTheme.canvas(for: colorScheme)
                    .frame(width: target.width, height: target.height)
                    .offset(x: target.origin.x, y: target.origin.y)
                    .opacity(Double(t))

                Image(decorative: image, scale: 1.0)
                    .resizable()
                    .scaledToFill()
                    .frame(width: clipRect.width, height: clipRect.height)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .offset(x: clipRect.origin.x, y: clipRect.origin.y)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .opacity(heroState.overlayOpacity)
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }

    private func aspectFitSize(imageSize: CGSize, in bounds: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }
}
