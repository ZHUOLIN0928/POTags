import AppKit
import SwiftUI
import POTagsCore

/// 按资源库目录隔离窗口与状态机：同一资源库严格单窗口，不同资源库允许独立多窗口且状态互不干扰。
@MainActor
final class LibraryWindowRegistry {
    static let shared = LibraryWindowRegistry()

    private var storesByDbDir: [String: AppStore] = [:]
    private weak var primaryStore: AppStore?

    private init() {}

    func registerPrimary(store: AppStore) {
        primaryStore = store
    }

    func normalizedKey(_ dbDir: String) -> String {
        POTagsDaemonPaths.standardizeDirectory(dbDir)
    }

    func isOpenInPrimaryWindow(dbDir: String) -> Bool {
        guard let primary = primaryStore else { return false }
        let key = normalizedKey(dbDir)
        return !key.isEmpty && normalizedKey(primary.activeLibraryDbDir) == key
    }

    func store(forLibraryDbDir dbDir: String) -> AppStore {
        let key = normalizedKey(dbDir)
        if let existing = storesByDbDir[key] {
            return existing
        }
        let store = AppStore()
        storesByDbDir[key] = store
        return store
    }

    func release(dbDir: String) {
        let key = normalizedKey(dbDir)
        if let store = storesByDbDir.removeValue(forKey: key) {
            store.cancelBackgroundWorkersForShutdown()
            Task { @MainActor in
                await store.daemonProcess.terminateManagedDaemonAsync()
            }
        }
    }

    func terminateSecondaryDaemons() {
        let stores = Array(storesByDbDir.values)
        for store in stores {
            store.cancelBackgroundWorkersForShutdown()
            Task { @MainActor in
                await store.daemonProcess.terminateManagedDaemonAsync()
            }
        }
    }
}

struct SecondaryLibraryWindowView: View {
    let dbDir: String
    @ViewState private var store: AppStore?

    var body: some View {
        Group {
            if let store {
                MainWorkspaceView(store: store)
                    .frame(minWidth: 1080, minHeight: 700)
                    .background(SeamlessTitlebarConfigurator())
            } else {
                ProgressView()
                    .frame(minWidth: 1080, minHeight: 700)
            }
        }
        .task(id: dbDir) {
            let isolated = LibraryWindowRegistry.shared.store(forLibraryDbDir: dbDir)
            store = isolated
            if isolated.launchPhase != .workspace || LibraryWindowRegistry.shared.normalizedKey(isolated.activeLibraryDbDir) != LibraryWindowRegistry.shared.normalizedKey(dbDir) {
                _ = await isolated.openExistingLibrary(dbDir: dbDir)
            }
        }
        .onDisappear {
            LibraryWindowRegistry.shared.release(dbDir: dbDir)
        }
    }
}
