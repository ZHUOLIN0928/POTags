import Foundation
import POTagsCore

@MainActor
extension AppStore {
    /// Never send the local prototype's IDs, or fixture data, to the daemon.
    var libraryToolsID: String? {
        guard rpcConnected, let socket = rpcBackend.boundSocketPath,
              socket == daemonBridge.daemonSocketPath,
              let id = daemonBridge.daemonLibraryId, !id.isEmpty else { return nil }
        switch dataSourceMode {
        case .goldenFixtures: return nil
        case .unixSocketRPC: return activeLibraryId == id ? id : nil
        case .localFolder:
            guard let path = daemonBridge.daemonDbPath,
                  POTagsDaemonPaths.standardizeFile(path) == POTagsDaemonPaths.databaseFilePath(forDbDir: activeLibraryDbDir)
            else { return nil }
            return id
        }
    }
}

enum LibraryTool: CaseIterable, Identifiable {
    case audit, export, undo, alignment

    var id: Self { self }

    var title: String {
        switch self {
        case .audit: "核查原片备份…"
        case .export: "跨盘续导…"
        case .undo: "撤销批量整理…"
        case .alignment: "多机对时…"
        }
    }

    var symbol: String {
        switch self {
        case .audit: "externaldrive.badge.checkmark"
        case .export: "arrow.up.right.square"
        case .undo: "arrow.uturn.backward"
        case .alignment: "clock.arrow.2.circlepath"
        }
    }
}

@MainActor
extension AppStore {
    /// No selection is required: histories and unfinished exports must remain
    /// reachable after a restart, even when no originals are mounted.
    var canPresentLibraryTool: Bool {
        launchPhase == .workspace && !isLightboxOpen && selection != .vault
            && libraryToolsID != nil && presentedLibraryTool == nil
            && !showExportSheet && !showLibraryManagerSheet && !showMergeSheet
            && !showRemapSheet && !showNewAlbumSheet && !showPersonReviewSheet
    }
}

@MainActor
extension AppStore {
    /// On a manual socket switch the visible library may still have a local
    /// snapshot ID. Resolve the actual daemon library before fetching assets;
    /// an already bound session incurs no extra RPC.
    func bindWorkspaceIfNeeded() async -> Bool {
        guard dataSourceMode == .unixSocketRPC, libraryToolsID == nil else { return true }
        let client = rpcBackend
        guard rpcConnected, let socket = client.boundSocketPath else { return false }
        do {
            let listing = try await client.libraryList()
            guard listing.dbPath.hasPrefix("/"),
                  let library = listing.libraries.first(where: {
                      $0.mergeState == "active" && !$0.libraryId.isEmpty &&
                      ($0.libraryId == listing.defaultLibraryId || (listing.defaultLibraryId == nil && $0.isPrimary))
                  }) else {
                throw POTagsBackendError.invalidState("本地服务没有可用的主资源库")
            }
            guard !Task.isCancelled, client === rpcBackend, dataSourceMode == .unixSocketRPC else { return false }
            daemonBridge.resetForNewLibrary()
            daemonBridge.daemonLibraryId = library.libraryId
            daemonBridge.daemonSocketPath = socket
            daemonBridge.daemonDbPath = listing.dbPath
            activeLibraryId = library.libraryId
            activeLibraryName = library.name
            activeLibraryDbDir = URL(fileURLWithPath: listing.dbPath).deletingLastPathComponent().path
            return true
        } catch {
            guard client === rpcBackend, dataSourceMode == .unixSocketRPC else { return false }
            showToast(error.localizedDescription, isError: true)
            return false
        }
    }
}
