import SwiftUI
import AppKit

/// 全局 `⌘K` 与面板内全键盘操控监听：
/// - 在工作区非选片、无 Sheet 时响应 `⌘K`（支持在文本输入框内随时切换）；
/// - 面板展开时托管 `↑ / ↓ / Enter / Esc`，严格尊重中文输入法候选态（`hasMarkedText`）。
struct CommandPaletteKeyMonitor: NSViewRepresentable {
    let isWorkspaceActive: Bool
    let isTriagePresented: Bool
    let isOpen: Bool
    let onToggle: (NSWindow) -> Void
    let onMove: (Int) -> Void
    let onConfirm: () -> Void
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
        view.isWorkspaceActive = isWorkspaceActive
        view.isTriagePresented = isTriagePresented
        view.isOpen = isOpen
        view.onToggle = onToggle
        view.onMove = onMove
        view.onConfirm = onConfirm
        view.onClose = onClose
    }

    final class MonitorView: NSView {
        var isWorkspaceActive: Bool = false
        var isTriagePresented: Bool = false
        var isOpen: Bool = false
        var onToggle: ((NSWindow) -> Void)?
        var onMove: ((Int) -> Void)?
        var onConfirm: (() -> Void)?
        var onClose: (() -> Void)?

        nonisolated(unsafe) private var eventMonitor: Any?
        nonisolated(unsafe) private var resignObserver: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            teardown()
            guard window != nil else { return }

            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }

            resignObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isOpen else { return }
                    self.onClose?()
                }
            }
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            guard isWorkspaceActive, let win = window, event.window === win else { return event }
            if win.attachedSheet != nil || isTriagePresented { return event }

            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])

            // ⌘K 开关（允许在文本输入中直接切换面板）
            if event.keyCode == 40, mods == [.command] {
                if !event.isARepeat {
                    onToggle?(win)
                }
                return nil
            }

            guard isOpen else { return event }
            guard mods.isEmpty else { return event }

            // 保护中文输入法选词与回车确认，避免抢占候选窗键盘事件
            if let textView = win.firstResponder as? NSTextView, textView.hasMarkedText() {
                return event
            }

            switch event.keyCode {
            case 53: // Escape
                onClose?()
                return nil
            case 126: // Up Arrow
                onMove?(-1)
                return nil
            case 125: // Down Arrow
                onMove?(1)
                return nil
            case 36, 76: // Return / Keypad Enter
                if !event.isARepeat {
                    onConfirm?()
                }
                return nil
            default:
                return event
            }
        }

        func teardown() {
            if let monitor = eventMonitor {
                NSEvent.removeMonitor(monitor)
                eventMonitor = nil
            }
            if let observer = resignObserver {
                NotificationCenter.default.removeObserver(observer)
                resignObserver = nil
            }
        }

        deinit {
            if let monitor = eventMonitor {
                NSEvent.removeMonitor(monitor)
            }
            if let observer = resignObserver {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }
}
