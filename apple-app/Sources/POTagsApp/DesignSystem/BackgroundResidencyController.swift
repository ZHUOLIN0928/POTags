import AppKit
import SwiftUI
import POTagsCore

/// macOS 原生后台常驻、顶部菜单栏状态入口与主窗口关闭确认控制器。
/// - 通过透明 `NSWindowDelegate` 转发代理拦截主窗口关闭（保留 SwiftUI 内部全部窗口代理回调）；
/// - 依据 `AppPreferences.windowCloseBehavior` 决定询问 / 转入后台 / 完全退出（自动保存断点）；
/// - 转入后台后隐藏主窗、保持 `potagsd` 与计算任务持续推进，并在顶部菜单栏展示实时状态与一键唤回/暂停/退出。
@MainActor
public final class BackgroundResidencyController: NSObject, NSMenuDelegate {
    public static let shared = BackgroundResidencyController()

    private weak var store: AppStore?
    private weak var mainWindow: NSWindow?
    private var delegateProxy: MainWindowCloseProxy?
    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?
    private var isQuittingExplicitly: Bool = false
    private var isShowingCloseAlert: Bool = false
    private var isBackgroundHidden: Bool = false

    private override init() {
        super.init()
    }

    public func bind(store: AppStore) {
        self.store = store
        refreshMenuBarVisibility()
    }

    public func attachMainWindow(_ window: NSWindow) {
        if mainWindow === window, delegateProxy != nil {
            return
        }
        mainWindow = window
        let existing = window.delegate
        if existing is MainWindowCloseProxy {
            return
        }
        let proxy = MainWindowCloseProxy(forwardingTo: existing) { [weak self] win in
            self?.handleMainWindowShouldClose(win) ?? true
        }
        delegateProxy = proxy
        window.delegate = proxy
    }

    public func refreshMenuBarVisibility() {
        guard let store else { return }
        let shouldShow = isBackgroundHidden || store.preferences.showMenuBarStatusItem
        if shouldShow {
            ensureStatusItemInstalled()
            updateStatusItemDisplay()
        } else {
            removeStatusItem()
        }
    }

    public func updateStatusItemDisplay() {
        guard let item = statusItem, let button = item.button, let store else { return }
        let activeJobs = activeComputeJobs(in: store)
        let isPaused = store.jobsState.status.globalPolicy == .paused
        let symbolName: String
        if !activeJobs.isEmpty && !isPaused {
            symbolName = "photo.stack.fill"
        } else {
            symbolName = "photo.stack"
        }
        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "POTags 后台状态") {
            image.isTemplate = true
            button.image = image
        }
        if !activeJobs.isEmpty && !isPaused {
            let pct = Int((store.jobsState.status.overallProgress * 100.0).rounded())
            button.title = pct > 0 && pct < 100 ? " \(pct)%" : ""
            button.toolTip = "POTags 正在后台计算 · \(pct)%"
        } else {
            button.title = ""
            button.toolTip = isBackgroundHidden ? "POTags 正在后台运行（点击恢复主窗口）" : "POTags"
        }
    }

    @discardableResult
    public func reopenMainWindow() -> Bool {
        isBackgroundHidden = false
        NSApp.activate(ignoringOtherApps: true)
        if let win = mainWindow ?? NSApp.windows.first(where: { $0.canBecomeMain && !$0.title.contains("设置") }) {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
            refreshMenuBarVisibility()
            return true
        }
        refreshMenuBarVisibility()
        return false
    }

    public func enterBackgroundMode(window: NSWindow?) {
        isBackgroundHidden = true
        ensureStatusItemInstalled()
        updateStatusItemDisplay()
        window?.orderOut(nil)
        store?.ensureJobTickerRunning()
    }

    public func requestFullQuit() {
        guard !isQuittingExplicitly else { return }
        isQuittingExplicitly = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.flushCheckpointsAndStopDaemon()
            NSApp.terminate(nil)
        }
    }

    /// 供原生自更新器调用：标记显式退出并立即关闭所有附着弹窗，防止 SwiftUI `.sheet` 阻断 `NSApp.terminate`。
    public func markExplicitQuitForSelfUpdate() {
        isQuittingExplicitly = true
        removeStatusItem()
        for window in NSApp.windows {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet)
            }
        }
    }

    /// 供 `applicationShouldTerminate` 调用：若通过 `⌘Q` 直接退出，异步刷盘断点并优雅停掉托管 `potagsd` 后放行退出。
    public func prepareForApplicationTermination() -> NSApplication.TerminateReply {
        for window in NSApp.windows {
            if let sheet = window.attachedSheet {
                window.endSheet(sheet)
            }
        }
        if isQuittingExplicitly {
            return .terminateNow
        }
        isQuittingExplicitly = true
        Task { @MainActor [weak self] in
            guard let self else {
                NSApp.reply(toApplicationShouldTerminate: true)
                return
            }
            await self.flushCheckpointsAndStopDaemon()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: - Window Close Interception

    private func handleMainWindowShouldClose(_ window: NSWindow) -> Bool {
        if isQuittingExplicitly {
            return true
        }
        guard let store else { return true }
        switch store.preferences.windowCloseBehavior {
        case .background:
            enterBackgroundMode(window: window)
            return false
        case .quit:
            requestFullQuit()
            return false
        case .ask:
            presentCloseConfirmationSheet(on: window, store: store)
            return false
        }
    }

    private func presentCloseConfirmationSheet(on window: NSWindow, store: AppStore) {
        guard !isShowingCloseAlert else { return }
        isShowingCloseAlert = true

        let activeJobs = activeComputeJobs(in: store)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "关闭 POTags 主窗口"
        if !activeJobs.isEmpty {
            let pct = Int((store.jobsState.status.overallProgress * 100.0).rounded())
            alert.informativeText = "还有 \(activeJobs.count) 项后台任务进行中（\(pct)%）。转入后台将继续处理，完全退出会保存当前进度。"
        } else {
            alert.informativeText = "转入后台可随时秒开并监听目录变更，完全退出会保留当前状态。"
        }
        alert.addButton(withTitle: "转入后台运行")
        alert.addButton(withTitle: "完全退出")
        alert.addButton(withTitle: "取消")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "记住我的选择"

        alert.beginSheetModal(for: window) { [weak self, weak window] response in
            Task { @MainActor [weak self, weak window] in
                guard let self else { return }
                self.isShowingCloseAlert = false
                let remember = alert.suppressionButton?.state == .on
                switch response {
                case .alertFirstButtonReturn:
                    if remember {
                        self.store?.preferences.windowCloseBehavior = .background
                    }
                    self.enterBackgroundMode(window: window)
                case .alertSecondButtonReturn:
                    if remember {
                        self.store?.preferences.windowCloseBehavior = .quit
                    }
                    self.requestFullQuit()
                default:
                    break
                }
            }
        }
    }

    // MARK: - Native Menu Bar Status Item

    private func ensureStatusItemInstalled() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
        statusMenu = menu
        updateStatusItemDisplay()
    }

    private func removeStatusItem() {
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
            statusMenu = nil
        }
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildStatusMenu(menu)
    }

    private func rebuildStatusMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let store else { return }

        let activeJobs = activeComputeJobs(in: store)
        let isPaused = store.jobsState.status.globalPolicy == .paused
        let summaryText: String
        if isPaused {
            summaryText = "后台计算已暂停（断点已保留）"
        } else if !activeJobs.isEmpty {
            let pct = Int((store.jobsState.status.overallProgress * 100.0).rounded())
            summaryText = "后台计算中 · \(pct)%（剩余 \(activeJobs.count) 项）"
        } else {
            summaryText = "后台待命 · 所有索引已就绪"
        }

        let header = NSMenuItem(title: summaryText, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "打开 POTags 主窗口", action: #selector(menuOpenMainWindow), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let tasksItem = NSMenuItem(title: "查看后台任务与断点...", action: #selector(menuOpenBackgroundTasks), keyEquivalent: "")
        tasksItem.target = self
        menu.addItem(tasksItem)

        let toggleTitle = isPaused ? "继续后台计算（断点续跑）" : "暂停全部后台任务"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(menuTogglePauseAll), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "完全退出 POTags（保存断点）", action: #selector(menuQuitCompletely), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func menuOpenMainWindow() {
        reopenMainWindow()
    }

    @objc private func menuOpenBackgroundTasks() {
        reopenMainWindow()
        store?.selectDestination(.backgroundTasks)
    }

    @objc private func menuTogglePauseAll() {
        guard let store else { return }
        let isPaused = store.jobsState.status.globalPolicy == .paused
        Task { @MainActor in
            await store.setJobPolicy(isPaused ? .auto : .paused)
            self.updateStatusItemDisplay()
        }
    }

    @objc private func menuQuitCompletely() {
        requestFullQuit()
    }

    private func activeComputeJobs(in store: AppStore) -> [BackgroundJob] {
        store.jobsState.status.jobs.filter { job in
            (job.status == .running || job.status == .queued)
                && job.totalItems > 0
                && job.processedItems < job.totalItems
        }
    }

    private func flushCheckpointsAndStopDaemon() async {
        guard let store else { return }
        store.cancelBackgroundWorkersForShutdown()
        await store.analysisCache.flush()
        await store.daemonProcess.terminateManagedDaemonAsync()
        removeStatusItem()
    }
}

/// 透明转发代理：拦截 `windowShouldClose` 同时把其余全部 `NSWindowDelegate` 回调完整转发给 SwiftUI 原代理。
private final class MainWindowCloseProxy: NSObject, NSWindowDelegate {
    private weak var originalDelegate: (any NSWindowDelegate)?
    private let shouldCloseHandler: @MainActor (NSWindow) -> Bool

    init(forwardingTo original: (any NSWindowDelegate)?, shouldClose: @escaping @MainActor (NSWindow) -> Bool) {
        self.originalDelegate = original
        self.shouldCloseHandler = shouldClose
        super.init()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        MainActor.assumeIsolated {
            shouldCloseHandler(sender)
        }
    }

    override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        return originalDelegate?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let orig = originalDelegate, orig.responds(to: aSelector) {
            return orig
        }
        return super.forwardingTarget(for: aSelector)
    }
}

/// 绑定主窗口到 `BackgroundResidencyController` 的轻量桥接视图（零副作用，不改动任何 toolbar 或拖窗属性）。
public struct MainWindowResidencyBinder: NSViewRepresentable {
    public init() {}
    public func makeNSView(context: Context) -> BinderView { BinderView() }
    public func updateNSView(_ nsView: BinderView, context: Context) {}

    public final class BinderView: NSView {
        public override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                Task { @MainActor in
                    BackgroundResidencyController.shared.attachMainWindow(window)
                }
            }
        }
    }
}
