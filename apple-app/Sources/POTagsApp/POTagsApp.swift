import SwiftUI
import AppKit
import POTagsCore

@main
struct POTagsApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ViewState private var store = AppStore()
    @ViewState private var didBootstrapPrimary: Bool = false

    private static let densityPresetSizes: [CGFloat] = [92, 128, 176, 244]

    var body: some Scene {
        Window("POTags", id: "main") {
            MainWorkspaceView(store: store)
                .frame(minWidth: 1080, minHeight: 700)
                .background(SeamlessTitlebarConfigurator())
                .background(MainWindowResidencyBinder())
                .task {
                    guard !didBootstrapPrimary else { return }
                    didBootstrapPrimary = true
                    LibraryWindowRegistry.shared.registerPrimary(store: store)
                    BackgroundResidencyController.shared.bind(store: store)
                    let daemonProc = store.daemonProcess
                    AppDelegate.onTerminateHandler = { [weak daemonProc] in
                        LibraryWindowRegistry.shared.terminateSecondaryDaemons()
                        daemonProc?.terminateManagedDaemon()
                    }
                    await store.bootstrapOnAppLaunch()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 1320, height: 840)
        .commands {
            SidebarCommands()

            CommandMenu("图库") {
                Button("命令面板与快速搜索...") {
                    store.toggleCommandPalette()
                }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(store.launchPhase != .workspace || store.triageState.isPresented)

                Button("搜索照片") {
                    guard store.canSearchCurrentView else { return }
                    store.searchFocusTrigger += 1
                }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!store.canSearchCurrentView)

                Button("全选照片") {
                    store.selectAllGridAssets()
                }
                .keyboardShortcut("a", modifiers: .command)
                .disabled(store.launchPhase != .workspace || store.isLightboxOpen || store.gridItems.isEmpty)

                Button("新建相簿...") {
                    store.addToAlbumTargetAssetIds = Array(store.selectionState.selectedAssetIds)
                    store.showNewAlbumSheet = true
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(store.launchPhase != .workspace)

                Button("导出...") {
                    store.exportInitialTab = 0
                    store.showExportSheet = true
                }
                .keyboardShortcut("e", modifiers: .command)
                .disabled(store.launchPhase != .workspace || store.assets.isEmpty)

                Divider()

                ForEach(LibraryTool.allCases) { tool in
                    Button(tool.title, systemImage: tool.symbol) {
                        store.presentedLibraryTool = tool
                    }
                    .disabled(!store.canPresentLibraryTool)
                }

                Divider()

                Button("显示 / 隐藏检视器") {
                    if !store.showInspector && store.selectionState.primarySelectedAssetId == nil,
                       let firstId = store.assets.first?.assetId {
                        store.selectionState.focusSingle(firstId)
                    }
                    withAnimation(POTagsTheme.springEmerge) {
                        store.showInspector.toggle()
                    }
                }
                .keyboardShortcut("i", modifiers: .command)
                .disabled(store.launchPhase != .workspace || store.selection == .backgroundTasks || store.selection == .vault || store.assets.isEmpty)

                Button("缩小") {
                    if store.isLightboxOpen {
                        store.dispatchLightboxZoom(.zoomOut)
                    } else {
                        let prev = Self.densityPresetSizes.last(where: { $0 < store.gridItemSize - 1 }) ?? Self.densityPresetSizes.first!
                        store.gridItemSize = prev
                    }
                }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(store.launchPhase != .workspace)

                Button("放大") {
                    if store.isLightboxOpen {
                        store.dispatchLightboxZoom(.zoomIn)
                    } else {
                        let next = Self.densityPresetSizes.first(where: { $0 > store.gridItemSize + 1 }) ?? Self.densityPresetSizes.last!
                        store.gridItemSize = next
                    }
                }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(store.launchPhase != .workspace)

                Button("还原缩放") {
                    store.dispatchLightboxZoom(.reset)
                }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(store.launchPhase != .workspace || !store.isLightboxOpen)

                Divider()

                Button("切换或管理资源库...") {
                    store.showLibraryManagerSheet = true
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])

                Button("重新开始引导...") {
                    store.showRestartOnboardingConfirm = true
                }
                .disabled(store.launchPhase == .onboarding || store.launchPhase == .scanning)
            }
        }

        WindowGroup("POTags 资源库", id: "library", for: String.self) { $dbDir in
            if let dbDir, !dbDir.isEmpty {
                SecondaryLibraryWindowView(dbDir: dbDir)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(width: 1320, height: 840)

        Settings {
            SettingsWindowView(store: store)
                .preferredColorScheme(store.preferences.appearanceMode.preferredColorScheme)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var onTerminateHandler: (() -> Void)?
    private var appearanceObservation: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.initial, .new]) { _, _ in
            Task { @MainActor in
                Self.updateAdaptiveDockIcon()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            BackgroundResidencyController.shared.prepareForApplicationTermination()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            Self.onTerminateHandler?()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            let restored = MainActor.assumeIsolated {
                BackgroundResidencyController.shared.reopenMainWindow()
            }
            if restored {
                return false
            }
        }
        return true
    }

    @MainActor
    private static func updateAdaptiveDockIcon() {
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let name = isDark ? "AppIcon-Dark" : "AppIcon-Light"
        let bundleURL = Bundle.main.url(forResource: name, withExtension: "png")
        let cwd = FileManager.default.currentDirectoryPath
        let fallbackPaths = [
            "\(cwd)/apple-app/Resources/\(name).png",
            "\(cwd)/Resources/\(name).png"
        ]
        let resolvedURL = bundleURL ?? fallbackPaths
            .first(where: { FileManager.default.fileExists(atPath: $0) })
            .map { URL(fileURLWithPath: $0) }
        if let url = resolvedURL, let img = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = img
        }
    }
}
