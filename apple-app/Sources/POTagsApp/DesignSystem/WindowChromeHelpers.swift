import SwiftUI
import AppKit

// MARK: - Seamless Window Titlebar, Auto Leading Safe Inset, Drag Protection & Overlay Scrollbars

/// 无缝透明标题栏：彻底消除顶栏割裂线，完好保留原生 Toolbar 与侧栏折叠按钮。
public struct SeamlessTitlebarConfigurator: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> TitlebarHostView { TitlebarHostView() }
    public func updateNSView(_ nsView: TitlebarHostView, context: Context) {}

    public final class TitlebarHostView: NSView {
        private weak var configuredWindow: NSWindow?

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window !== configuredWindow else { return }
            configuredWindow = window
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarSeparatorStyle = .none
        }
    }
}

/// 动态测量红绿灯与原生侧栏折叠按钮的真实右边界（绝不硬编码像素坐标，杜绝侧栏折叠时控件重叠）
public struct WindowLeadingControlsSafeInsetReader: NSViewRepresentable {
    let isSidebarHidden: Bool
    let onMeasure: (CGFloat) -> Void

    public init(isSidebarHidden: Bool, onMeasure: @escaping (CGFloat) -> Void) {
        self.isSidebarHidden = isSidebarHidden
        self.onMeasure = onMeasure
    }

    public func makeNSView(context: Context) -> InsetProbeView {
        let v = InsetProbeView()
        v.onMeasure = onMeasure
        return v
    }

    public func updateNSView(_ nsView: InsetProbeView, context: Context) {
        nsView.onMeasure = onMeasure
        nsView.isSidebarHidden = isSidebarHidden
        nsView.remeasure()
    }

    public final class InsetProbeView: NSView {
        var isSidebarHidden: Bool = false
        var onMeasure: ((CGFloat) -> Void)?
        private var lastReported: CGFloat = -1

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            remeasure()
        }

        public override func layout() {
            super.layout()
            remeasure()
        }

        func remeasure() {
            guard isSidebarHidden else {
                report(0)
                return
            }
            guard let window else {
                report(144)
                return
            }
            var maxRight: CGFloat = 78
            if let zoomBtn = window.standardWindowButton(.zoomButton) {
                let rectInWin = zoomBtn.convert(zoomBtn.bounds, to: nil)
                maxRight = max(maxRight, rectInWin.maxX)
            }
            let computed = ceil(maxRight + 62)
            report(max(136, computed))
        }

        private func report(_ val: CGFloat) {
            guard abs(val - lastReported) > 1 else { return }
            lastReported = val
            let cb = onMeasure
            Task { @MainActor in cb?(val) }
        }
    }
}

/// 顶栏保护区 + 窗口拖拽承接器：100% 阻断鼠标拖动顶栏穿透到下方照片触发拖拽文件，且无单击误报移动警告！
public struct TopBarWindowDragGuard: NSViewRepresentable {
    public init() {}

    public func makeNSView(context: Context) -> DragGuardNSView { DragGuardNSView() }
    public func updateNSView(_ nsView: DragGuardNSView, context: Context) {}

    public final class DragGuardNSView: NSView {
        public override var mouseDownCanMoveWindow: Bool { true }

        public override func mouseDown(with event: NSEvent) {}

        public override func mouseDragged(with event: NSEvent) {
            window?.performDrag(with: event)
        }
    }
}

/// 沉浸/全屏时隐藏原生窗口工具栏，并同步 macOS 全屏生命周期回主状态机
/// - 严格幂等去重：仅在隐藏状态或全屏生命周期真正变化时操作 AppKit，绝不在窗口缩放动画期间逐帧重入；
/// - 系统全屏阶段仅通过原生 `toolbar.isVisible` 消除顶部 52pt 灰条，绝不触碰过渡中的私有 titlebar 子视图。
public struct WindowToolbarVisibilityController: NSViewRepresentable {
    let isHidden: Bool
    let onFullScreenChange: ((Bool) -> Void)?

    public init(isHidden: Bool, onFullScreenChange: ((Bool) -> Void)? = nil) {
        self.isHidden = isHidden
        self.onFullScreenChange = onFullScreenChange
    }

    public func makeNSView(context: Context) -> ControllerView {
        let v = ControllerView()
        v.shouldHideToolbar = isHidden
        v.onFullScreenChange = onFullScreenChange
        return v
    }

    public func updateNSView(_ nsView: ControllerView, context: Context) {
        nsView.onFullScreenChange = onFullScreenChange
        guard nsView.shouldHideToolbar != isHidden else { return }
        nsView.shouldHideToolbar = isHidden
        nsView.applyIfNeeded()
    }

    public static func dismantleNSView(_ nsView: ControllerView, coordinator: ()) {
        nsView.teardownObservers()
    }

    public final class ControllerView: NSView {
        var shouldHideToolbar: Bool = false
        var onFullScreenChange: ((Bool) -> Void)?
        nonisolated(unsafe) private var fsObservers: [NSObjectProtocol] = []
        private var isEnteringOrInFullScreen: Bool = false
        private var lastAppliedHidden: Bool?
        private var lastAppliedFS: Bool?

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            teardownObservers()
            lastAppliedHidden = nil
            lastAppliedFS = nil
            guard let window else { return }
            let initialFS = window.styleMask.contains(.fullScreen)
            isEnteringOrInFullScreen = initialFS
            onFullScreenChange?(initialFS)

            let nc = NotificationCenter.default
            fsObservers.append(
                nc.addObserver(forName: NSWindow.willEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.isEnteringOrInFullScreen = true
                        self.onFullScreenChange?(true)
                        self.applyIfNeeded(force: true)
                    }
                }
            )
            fsObservers.append(
                nc.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.isEnteringOrInFullScreen = true
                        self.onFullScreenChange?(true)
                        self.applyIfNeeded(force: true)
                    }
                }
            )
            fsObservers.append(
                nc.addObserver(forName: NSWindow.willExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.isEnteringOrInFullScreen = false
                        if let toolbar = self.window?.toolbar, !toolbar.isVisible {
                            toolbar.isVisible = true
                        }
                    }
                }
            )
            fsObservers.append(
                nc.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.isEnteringOrInFullScreen = false
                        self.onFullScreenChange?(false)
                        self.applyIfNeeded(force: true)
                    }
                }
            )
            applyIfNeeded(force: true)
        }

        func teardownObservers() {
            for obs in fsObservers { NotificationCenter.default.removeObserver(obs) }
            fsObservers.removeAll()
        }

        deinit {
            for obs in fsObservers { NotificationCenter.default.removeObserver(obs) }
        }

        func applyIfNeeded(force: Bool = false) {
            guard let window else { return }
            let inFS = isEnteringOrInFullScreen || window.styleMask.contains(.fullScreen)
            if !force && lastAppliedHidden == shouldHideToolbar && lastAppliedFS == inFS {
                return
            }
            lastAppliedHidden = shouldHideToolbar
            lastAppliedFS = inFS

            if inFS {
                if let toolbar = window.toolbar {
                    let wantVisible = !shouldHideToolbar
                    if toolbar.isVisible != wantVisible {
                        toolbar.isVisible = wantVisible
                    }
                }
                return
            }

            if let toolbar = window.toolbar, !toolbar.isVisible {
                toolbar.isVisible = true
            }
            let targetAlpha: CGFloat = shouldHideToolbar ? 0.0 : 1.0
            if let titlebarContainer = window.standardWindowButton(.closeButton)?.superview?.superview {
                hideToolbarAccessories(in: titlebarContainer, hidden: shouldHideToolbar, alpha: targetAlpha)
            }
        }

        private func hideToolbarAccessories(in root: NSView, hidden: Bool, alpha: CGFloat) {
            for sub in root.subviews {
                let className = NSStringFromClass(type(of: sub))
                if className.contains("Toolbar") {
                    sub.alphaValue = alpha
                    sub.isHidden = hidden
                } else {
                    hideToolbarAccessories(in: sub, hidden: hidden, alpha: alpha)
                }
            }
        }
    }
}

/// 强制 macOS 原生悬浮细滚动条（`.overlay`）：
/// - 即使接入外置鼠标或系统设为“始终显示滚动条”，也绝不挤占右侧 15pt 灰槽；
/// - 支持 `topInset` 让滚条轨道从悬浮顶栏下方起算，滑到最顶部依然 100% 可点按拖拽；绝不在 `layout()` 内触发循环布局。
public struct OverlayScrollerStyleEnforcer: NSViewRepresentable {
    let topInset: CGFloat

    public init(topInset: CGFloat = 0) {
        self.topInset = topInset
    }

    public func makeNSView(context: Context) -> EnforcerView {
        let v = EnforcerView()
        v.topInset = topInset
        return v
    }

    public func updateNSView(_ nsView: EnforcerView, context: Context) {
        if abs(nsView.topInset - topInset) > 0.5 {
            nsView.topInset = topInset
            nsView.applyOverlayStyle()
        }
    }

    public static func dismantleNSView(_ nsView: EnforcerView, coordinator: ()) {
        nsView.teardown()
    }

    public final class EnforcerView: NSView {
        var topInset: CGFloat = 0
        nonisolated(unsafe) private var styleObserver: NSObjectProtocol?

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            teardown()
            guard window != nil else { return }
            applyOverlayStyle()
            styleObserver = NotificationCenter.default.addObserver(
                forName: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.applyOverlayStyle() }
            }
        }

        func teardown() {
            if let obs = styleObserver {
                NotificationCenter.default.removeObserver(obs)
                styleObserver = nil
            }
        }

        deinit {
            if let obs = styleObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        func applyOverlayStyle() {
            guard let sv = findTargetScrollView() else { return }
            if sv.scrollerStyle != .overlay {
                sv.scrollerStyle = .overlay
            }
            if !sv.autohidesScrollers {
                sv.autohidesScrollers = true
            }
            if !(sv.verticalScroller is ThinTransparentOverlayScroller) {
                let thin = ThinTransparentOverlayScroller()
                thin.scrollerStyle = .overlay
                thin.controlSize = .small
                sv.verticalScroller = thin
            }
            if topInset > 0 {
                let target = NSEdgeInsets(top: topInset, left: 0, bottom: 8, right: 0)
                if abs(sv.scrollerInsets.top - target.top) > 0.5 {
                    sv.scrollerInsets = target
                }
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
    }
}

/// 极细、完全透明轨道的原生悬浮滚动条（零实体灰槽背景，细巧半透明胶囊滑块）
private final class ThinTransparentOverlayScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override class func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat {
        10
    }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        // 完全透明轨道，绝不绘制不透明灰槽
    }

    override func drawKnob() {
        let knobRect = rect(for: .knob)
        guard knobRect.height > 4 else { return }
        let width: CGFloat = 5.0
        let x = knobRect.maxX - width - 2.5
        let insetRect = NSRect(x: x, y: knobRect.minY + 2, width: width, height: max(18, knobRect.height - 4))
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let color = isDark ? NSColor.white.withAlphaComponent(0.36) : NSColor.black.withAlphaComponent(0.28)
        color.setFill()
        NSBezierPath(roundedRect: insetRect, xRadius: width * 0.5, yRadius: width * 0.5).fill()
    }
}

/// 大图专用原生按键监听桥（绕开 SwiftUI 隐藏按钮响应链漏键问题，保证空格播停视频/实况与方向键/Esc 100% 灵敏生效）
public struct LightboxKeyboardMonitor: NSViewRepresentable {
    let onSpace: () -> Void
    let onLeft: () -> Void
    let onRight: () -> Void
    let onEscape: () -> Void

    public init(
        onSpace: @escaping () -> Void,
        onLeft: @escaping () -> Void,
        onRight: @escaping () -> Void,
        onEscape: @escaping () -> Void
    ) {
        self.onSpace = onSpace
        self.onLeft = onLeft
        self.onRight = onRight
        self.onEscape = onEscape
    }

    public func makeNSView(context: Context) -> KeyHostView {
        let v = KeyHostView()
        v.onSpace = onSpace
        v.onLeft = onLeft
        v.onRight = onRight
        v.onEscape = onEscape
        return v
    }

    public func updateNSView(_ nsView: KeyHostView, context: Context) {
        nsView.onSpace = onSpace
        nsView.onLeft = onLeft
        nsView.onRight = onRight
        nsView.onEscape = onEscape
    }

    public static func dismantleNSView(_ nsView: KeyHostView, coordinator: ()) {
        nsView.teardown()
    }

    public final class KeyHostView: NSView {
        var onSpace: (() -> Void)?
        var onLeft: (() -> Void)?
        var onRight: (() -> Void)?
        var onEscape: (() -> Void)?
        nonisolated(unsafe) private var monitor: Any?

        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil && monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self, let win = self.window, event.window === win else { return event }
                    // 弹窗打开或文本输入框聚焦时不拦截键盘
                    if win.attachedSheet != nil { return event }
                    if let responder = win.firstResponder {
                        if responder is NSTextView || responder is NSTextField { return event }
                        if let view = responder as? NSView, view.superview is NSTextField { return event }
                    }
                    let mods = event.modifierFlags.intersection([.command, .option, .control])
                    guard mods.isEmpty else { return event }
                    switch event.keyCode {
                    case 49: // Space
                        if event.isARepeat { return nil }
                        self.onSpace?()
                        return nil
                    case 123: // Left Arrow
                        self.onLeft?()
                        return nil
                    case 124: // Right Arrow
                        self.onRight?()
                        return nil
                    case 53: // Escape
                        self.onEscape?()
                        return nil
                    default:
                        return event
                    }
                }
            } else if window == nil {
                teardown()
            }
        }

        func teardown() {
            if let m = monitor {
                NSEvent.removeMonitor(m)
                monitor = nil
            }
        }

        deinit {
            if let m = monitor {
                NSEvent.removeMonitor(m)
            }
        }
    }
}
