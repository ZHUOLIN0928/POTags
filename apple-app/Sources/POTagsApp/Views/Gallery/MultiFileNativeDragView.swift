import SwiftUI
import AppKit
import POTagsCore

/// macOS 原生多文件拖拽源（AppKit `NSDraggingSource`）：
/// - 选中 N 张照片拖到桌面/访达/相簿时一次性完整携带全部真实原图 `NSURL`；
/// - 拖拽预览渲染真实圆角照片缩略图堆叠（含多选角标），彻底告别通用 HEIC 文件图标；
/// - 拖拽开始瞬间通知网格层取消拉框手势，绝不清除多选态或留下卡死选框。
struct MultiFileDragTriggerOverlay: NSViewRepresentable {
    let urlsProvider: () -> [URL]
    let onDragInteractionActive: (Bool) -> Void
    let onDragWillBegin: () -> Void
    let onPrimaryClick: () -> Void

    func makeNSView(context: Context) -> DragSourceNSView {
        let view = DragSourceNSView()
        view.urlsProvider = urlsProvider
        view.onDragInteractionActive = onDragInteractionActive
        view.onDragWillBegin = onDragWillBegin
        view.onPrimaryClick = onPrimaryClick
        return view
    }

    func updateNSView(_ nsView: DragSourceNSView, context: Context) {
        nsView.urlsProvider = urlsProvider
        nsView.onDragInteractionActive = onDragInteractionActive
        nsView.onDragWillBegin = onDragWillBegin
        nsView.onPrimaryClick = onPrimaryClick
    }

    static func dismantleNSView(_ nsView: DragSourceNSView, coordinator: ()) {
        nsView.releaseDragInteractionIfNeeded()
    }

    final class DragSourceNSView: NSView, NSDraggingSource {
        var urlsProvider: (() -> [URL])?
        var onDragInteractionActive: ((Bool) -> Void)?
        var onDragWillBegin: (() -> Void)?
        var onPrimaryClick: (() -> Void)?

        private var mouseDownEvent: NSEvent?
        private var mouseDownPoint: NSPoint = .zero
        private var didStartDrag: Bool = false
        private var isDragInteractionActive: Bool = false

        override func viewWillMove(toSuperview newSuperview: NSView?) {
            if newSuperview == nil {
                releaseDragInteractionIfNeeded()
            }
            super.viewWillMove(toSuperview: newSuperview)
        }

        func releaseDragInteractionIfNeeded() {
            mouseDownEvent = nil
            didStartDrag = false
            if isDragInteractionActive {
                isDragInteractionActive = false
                onDragInteractionActive?(false)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            bounds.contains(point) ? self : nil
        }

        override func mouseDown(with event: NSEvent) {
            mouseDownEvent = event
            mouseDownPoint = convert(event.locationInWindow, from: nil)
            didStartDrag = false
            isDragInteractionActive = true
            onDragInteractionActive?(true)
        }

        override func mouseDragged(with event: NSEvent) {
            guard !didStartDrag, let downEvent = mouseDownEvent else { return }
            let current = convert(event.locationInWindow, from: nil)
            let dist = hypot(current.x - mouseDownPoint.x, current.y - mouseDownPoint.y)
            guard dist >= 6 else { return }

            let urls = urlsProvider?() ?? []
            guard !urls.isEmpty else { return }
            didStartDrag = true
            onDragWillBegin?()

            var items: [NSDraggingItem] = []
            items.reserveCapacity(urls.count)
            let baseSize = CGSize(width: 96, height: 96)
            let origin = NSPoint(x: current.x - baseSize.width * 0.5, y: current.y - baseSize.height * 0.5)
            let totalCount = urls.count

            for (idx, url) in urls.enumerated() {
                let dragItem = NSDraggingItem(pasteboardWriter: url as NSURL)
                let stackIdx = min(idx, 3)
                let offset = CGFloat(stackIdx) * 4.0
                let frame = NSRect(
                    x: origin.x + offset,
                    y: origin.y - offset,
                    width: baseSize.width,
                    height: baseSize.height
                )
                // 仅前 4 张绘制真实照片缩略图堆叠，顶层叠加多选数量角标
                let previewImage: NSImage
                if idx < 4 {
                    previewImage = Self.makeRoundedPhotoPreview(
                        for: url,
                        size: baseSize,
                        badgeCount: (idx == 0 && totalCount > 1) ? totalCount : nil
                    )
                } else {
                    previewImage = NSImage(size: NSSize(width: 1, height: 1))
                }
                dragItem.setDraggingFrame(frame, contents: previewImage)
                items.append(dragItem)
            }

            beginDraggingSession(with: items, event: downEvent, source: self)
        }

        override func mouseUp(with event: NSEvent) {
            let shouldClick = !didStartDrag && bounds.contains(convert(event.locationInWindow, from: nil))
            releaseDragInteractionIfNeeded()
            if shouldClick {
                onPrimaryClick?()
            }
        }

        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            .copy
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            releaseDragInteractionIfNeeded()
        }

        private static func makeRoundedPhotoPreview(for url: URL, size: CGSize, badgeCount: Int?) -> NSImage {
            // Memory-only lookup during mouseDragged avoids blocking the main thread on disk I/O.
            let cgImg = ThumbnailCache.shared.cachedMemoryImage(for: url.path, maxPixelSize: 512, fallbackPixelSize: 360)

            let img = NSImage(size: size)
            img.lockFocus()
            defer { img.unlockFocus() }

            let rect = NSRect(origin: .zero, size: size).insetBy(dx: 2, dy: 2)
            let clipPath = NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10)
            clipPath.addClip()

            if let cgImg {
                let iw = CGFloat(cgImg.width)
                let ih = CGFloat(cgImg.height)
                let scale = max(rect.width / max(1, iw), rect.height / max(1, ih))
                let drawW = iw * scale
                let drawH = ih * scale
                let drawRect = NSRect(
                    x: rect.midX - drawW * 0.5,
                    y: rect.midY - drawH * 0.5,
                    width: drawW,
                    height: drawH
                )
                NSImage(cgImage: cgImg, size: NSSize(width: iw, height: ih))
                    .draw(in: drawRect, from: .zero, operation: .copy, fraction: 1.0)
            } else {
                NSColor.controlBackgroundColor.setFill()
                rect.fill()
                if let symbol = NSImage(systemSymbolName: "photo", accessibilityDescription: nil) {
                    let config = NSImage.SymbolConfiguration(pointSize: 28, weight: .regular)
                        .applying(NSImage.SymbolConfiguration(hierarchicalColor: .secondaryLabelColor))
                    let configured = symbol.withSymbolConfiguration(config) ?? symbol
                    let iconSize = configured.size
                    let iconRect = NSRect(
                        x: rect.midX - iconSize.width * 0.5,
                        y: rect.midY - iconSize.height * 0.5,
                        width: iconSize.width,
                        height: iconSize.height
                    )
                    configured.draw(in: iconRect)
                }
            }

            NSColor.white.withAlphaComponent(0.45).setStroke()
            clipPath.lineWidth = 1.5
            clipPath.stroke()

            if let badgeCount, badgeCount > 1 {
                let text = "\(badgeCount)" as NSString
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: NSColor.white
                ]
                let textSize = text.size(withAttributes: attrs)
                let pillW = max(22, textSize.width + 12)
                let pillH: CGFloat = 20
                let pillRect = NSRect(x: rect.maxX - pillW - 5, y: rect.maxY - pillH - 5, width: pillW, height: pillH)
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: pillRect, xRadius: pillH * 0.5, yRadius: pillH * 0.5).fill()
                text.draw(
                    at: NSPoint(x: pillRect.midX - textSize.width * 0.5, y: pillRect.midY - textSize.height * 0.5),
                    withAttributes: attrs
                )
            }
            return img
        }
    }
}

/// 监听 ⌃ Control / ⌘ Command + 滚轮缩放网格密度
struct GridCtrlScrollZoomMonitor: NSViewRepresentable {
    let isActive: Bool
    let onZoomDelta: (Double) -> Void

    func makeNSView(context: Context) -> MonitorView {
        let v = MonitorView()
        v.isActive = isActive
        v.onZoomDelta = onZoomDelta
        return v
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.isActive = isActive
        nsView.onZoomDelta = onZoomDelta
    }

    static func dismantleNSView(_ nsView: MonitorView, coordinator: ()) {
        nsView.teardown()
    }

    final class MonitorView: NSView {
        var isActive: Bool = true
        var onZoomDelta: ((Double) -> Void)?
        nonisolated(unsafe) private var monitor: Any?
        private weak var trackedScrollView: NSScrollView?
        private var smoothTargetY: CGFloat?
        nonisolated(unsafe) private var smoothTimer: Timer?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil && monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                    guard let self, self.isActive, event.window === self.window else { return event }
                    let mods = event.modifierFlags.intersection([.control, .command])
                    if !mods.isEmpty {
                        let dy = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.45 : event.scrollingDeltaY * 8.0
                        guard abs(dy) > 0.1 else { return nil }
                        let cb = self.onZoomDelta
                        Task { @MainActor in cb?(Double(dy)) }
                        return nil
                    }
                    // 非 Apple 离散按行滚轮平滑插值（触控板高精度滚动直接放行）
                    if !event.hasPreciseScrollingDeltas && abs(event.scrollingDeltaY) > 0.01 && abs(event.scrollingDeltaX) < 0.01 {
                        if self.handleDiscreteMouseWheel(event) {
                            return nil
                        }
                    }
                    return event
                }
            } else if window == nil {
                teardown()
            }
        }

        private func resolveEnclosingScrollView(for event: NSEvent) -> NSScrollView? {
            guard let contentView = window?.contentView else { return nil }
            let hit = contentView.hitTest(event.locationInWindow)
            var cursor = hit
            while let view = cursor {
                if let sv = view as? NSScrollView {
                    if sv === self.enclosingScrollView || self.isDescendant(of: sv) || sv.isDescendant(of: self.superview ?? self) {
                        return sv
                    }
                    return nil
                }
                cursor = view.superview
            }
            return nil
        }

        private func handleDiscreteMouseWheel(_ event: NSEvent) -> Bool {
            guard let sv = resolveEnclosingScrollView(for: event),
                  let docView = sv.documentView else { return false }
            let clip = sv.contentView
            let maxY = max(0, docView.bounds.height - clip.bounds.height)
            guard maxY > 1 else { return false }
            let currentY = clip.bounds.origin.y
            let baseY = (trackedScrollView === sv ? smoothTargetY : nil) ?? currentY
            let step = -event.scrollingDeltaY * 36.0
            trackedScrollView = sv
            smoothTargetY = min(maxY, max(0, baseY + step))
            startSmoothScrollTimer()
            return true
        }

        private func startSmoothScrollTimer() {
            guard smoothTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.stepSmoothScroll()
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            smoothTimer = timer
        }

        @MainActor
        private func stepSmoothScroll() {
            guard let sv = trackedScrollView, let targetY = smoothTargetY else {
                stopSmoothScroll()
                return
            }
            let clip = sv.contentView
            let current = clip.bounds.origin
            let diff = targetY - current.y
            if abs(diff) < 0.6 {
                clip.scroll(to: NSPoint(x: current.x, y: targetY))
                sv.reflectScrolledClipView(clip)
                stopSmoothScroll()
                return
            }
            let nextY = current.y + diff * 0.22
            clip.scroll(to: NSPoint(x: current.x, y: nextY))
            sv.reflectScrolledClipView(clip)
        }

        private func stopSmoothScroll() {
            smoothTimer?.invalidate()
            smoothTimer = nil
            smoothTargetY = nil
        }

        func teardown() {
            stopSmoothScroll()
            if let m = monitor {
                NSEvent.removeMonitor(m)
                monitor = nil
            }
        }

        deinit {
            smoothTimer?.invalidate()
            if let m = monitor {
                NSEvent.removeMonitor(m)
            }
        }
    }
}
