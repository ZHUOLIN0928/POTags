import SwiftUI
import AppKit

/// 极速选片本地键盘监听（独立于 QuickLook 与文本框，零焦点抢占）。
struct TriageKeyMonitor: NSViewRepresentable {
    let isActive: Bool
    let onPrev: () -> Void
    let onNext: () -> Void
    let onKeep: () -> Void
    let onReject: () -> Void
    let onRating: (Int) -> Void
    let onUndo: () -> Void
    let onClose: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        sync(view)
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        sync(nsView)
    }

    static func dismantleNSView(_ nsView: MonitorView, coordinator: ()) {
        nsView.teardown()
    }

    private func sync(_ view: MonitorView) {
        view.isActive = isActive
        view.onPrev = onPrev
        view.onNext = onNext
        view.onKeep = onKeep
        view.onReject = onReject
        view.onRating = onRating
        view.onUndo = onUndo
        view.onClose = onClose
    }

    final class MonitorView: NSView {
        var isActive: Bool = false
        var onPrev: (() -> Void)?
        var onNext: (() -> Void)?
        var onKeep: (() -> Void)?
        var onReject: (() -> Void)?
        var onRating: ((Int) -> Void)?
        var onUndo: (() -> Void)?
        var onClose: (() -> Void)?

        nonisolated(unsafe) private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            teardown()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard isActive, let win = window, event.window === win else { return event }
            if win.attachedSheet != nil { return event }
            if isTextInputFirstResponder(in: win) { return event }

            let mods = event.modifierFlags.intersection([.command, .option, .control])
            guard mods.isEmpty else { return event }

            switch event.keyCode {
            case 53: // Escape
                onClose?()
                return nil
            case 123: // Left Arrow
                onPrev?()
                return nil
            case 124: // Right Arrow
                onNext?()
                return nil
            case 49: // Space
                if !event.isARepeat { onKeep?() }
                return nil
            case 51, 117: // Backspace / Forward Delete
                if !event.isARepeat { onReject?() }
                return nil
            default:
                break
            }

            guard let chars = event.charactersIgnoringModifiers?.lowercased(), chars.count == 1 else {
                return event
            }
            switch chars {
            case "k":
                onPrev?()
                return nil
            case "j":
                onNext?()
                return nil
            case "f":
                if !event.isARepeat { onKeep?() }
                return nil
            case "x":
                if !event.isARepeat { onReject?() }
                return nil
            case "z":
                if !event.isARepeat { onUndo?() }
                return nil
            case "0", "1", "2", "3", "4", "5":
                if !event.isARepeat, let level = Int(chars) {
                    onRating?(level)
                }
                return nil
            default:
                return event
            }
        }

        private func isTextInputFirstResponder(in win: NSWindow) -> Bool {
            guard let responder = win.firstResponder else { return false }
            if responder is NSTextView { return true }
            if let view = responder as? NSView, view is NSTextField { return true }
            return false
        }

        func teardown() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        deinit {
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
        }
    }
}
