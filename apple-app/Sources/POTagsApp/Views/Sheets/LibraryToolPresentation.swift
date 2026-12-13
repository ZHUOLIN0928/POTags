import SwiftUI

/// A single presentation slot keeps sheets mutually exclusive. Dismiss stale
/// selections before another library or data source can consume their actions.
struct LibraryToolPresentation: ViewModifier {
    @Bindable var store: AppStore

    func body(content: Content) -> some View {
        content
            .sheet(item: $store.presentedLibraryTool) { tool in
                switch tool {
                case .audit: BackupAuditSheet(store: store)
                case .export: ResumableExportSheet(store: store)
                case .undo: BatchUndoSheet(store: store)
                case .alignment: ClockAlignmentSheet(store: store)
                }
            }
            .onChange(of: store.libraryToolsID) { store.presentedLibraryTool = nil }
            .onChange(of: store.dataSourceMode) { store.presentedLibraryTool = nil }
            .onChange(of: store.activeLibraryDbDir) { store.presentedLibraryTool = nil }
            .onChange(of: store.launchPhase) { store.presentedLibraryTool = nil }
    }
}
