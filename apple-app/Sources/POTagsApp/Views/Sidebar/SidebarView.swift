import SwiftUI
import AppKit
import POTagsCore

/// 原生 macOS 26/27 `List(selection:)` 侧边栏：
/// - 严禁 Glass-on-Glass：底部采用贴合窗口大圆角的克制无玻璃紧凑状态行；
/// - 实用工具区明确提供“后台活动”与“设置”直达入口（零隐藏入口，同时支持 ⌘,）；
/// - 人物详情期间保持“人物”高亮；支持相簿右键重命名/删除/导出与拖拽照片入簿。
public struct SidebarView: View {
    @Environment(\.openSettings) private var openSettings
    @Bindable var store: AppStore

    @ViewState private var renamingAlbum: AlbumSummary?
    @ViewState private var renameAlbumText: String = ""
    @ViewState private var deletingAlbum: AlbumSummary?
    @FocusState private var isRenameFocused: Bool

    @AppStorage("potags.sidebar.expanded.library") private var isLibraryExpanded: Bool = true
    @AppStorage("potags.sidebar.expanded.categories") private var isCategoriesExpanded: Bool = true
    @AppStorage("potags.sidebar.expanded.albums") private var isAlbumsExpanded: Bool = true
    @AppStorage("potags.sidebar.expanded.utilities") private var isUtilitiesExpanded: Bool = true

    public init(store: AppStore) {
        self.store = store
    }

    private var selectionBinding: Binding<SidebarDestination?> {
        Binding(
            get: {
                if store.storyboardState.isPresented { return nil }
                if case .person = store.selection {
                    return .people
                }
                return store.selection
            },
            set: { newValue in
                guard let newValue else { return }
                store.storyboardState.isPresented = false
                store.selectDestination(newValue)
            }
        )
    }

    private static let libraryPinnedIds: Set<String> = [
        "smart-photos", "smart-videos", "smart-recent", "smart-favorites"
    ]
    private static let utilityAlbumOrder: [String] = [
        "smart-duplicates", "smart-blurry", "smart-privacy-review", "smart-offline"
    ]
    private static let utilityAlbumIds: Set<String> = Set(utilityAlbumOrder)

    public var body: some View {
        var smartById: [String: AlbumSummary] = [:]
        var categoryAlbums: [AlbumSummary] = []
        smartById.reserveCapacity(store.smartAlbums.count)
        categoryAlbums.reserveCapacity(store.smartAlbums.count)
        for album in store.smartAlbums {
            smartById[album.albumId] = album
            if !Self.libraryPinnedIds.contains(album.albumId) && !Self.utilityAlbumIds.contains(album.albumId) {
                categoryAlbums.append(album)
            }
        }
        let utilityAlbums: [AlbumSummary] = Self.utilityAlbumOrder.compactMap { id -> AlbumSummary? in
            if id == "smart-privacy-review" && !store.preferences.enablePrivacySuggestions { return nil }
            return smartById[id]
        }

        return VStack(spacing: 0) {
            List(selection: selectionBinding) {
            Section(isExpanded: $isLibraryExpanded) {
                sidebarItem(title: "全部照片", symbol: "photo.on.rectangle.angled") {
                    SidebarAllPhotosCount(store: store)
                }
                .tag(SidebarDestination.allPhotos)

                if let photosOnly = smartById["smart-photos"] {
                    sidebarItem(title: photosOnly.title, symbol: photosOnly.systemSymbol, count: photosOnly.assetCount)
                        .tag(SidebarDestination.album(photosOnly.albumId))
                }

                if let videosOnly = smartById["smart-videos"] {
                    sidebarItem(title: videosOnly.title, symbol: videosOnly.systemSymbol, count: videosOnly.assetCount)
                        .tag(SidebarDestination.album(videosOnly.albumId))
                }

                sidebarItem(title: "人物", symbol: "person.2") {
                    SidebarPeopleCount(store: store)
                }
                .tag(SidebarDestination.people)

                sidebarItem(title: "地点", symbol: "map") {
                    SidebarPlacesCount(placesState: store.placesState)
                }
                .tag(SidebarDestination.places)

                Button { store.openStoryboard() } label: {
                    sidebarItem(title: "故事板", symbol: "rectangle.3.group", count: nil)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 6, isSelected: store.storyboardState.isPresented, fillWhenIdle: false))

                if let recent = smartById["smart-recent"] {
                    sidebarItem(title: recent.title, symbol: recent.systemSymbol, count: recent.assetCount)
                        .tag(SidebarDestination.album(recent.albumId))
                }

                if let fav = smartById["smart-favorites"] {
                    sidebarItem(title: fav.title, symbol: fav.systemSymbol, count: fav.assetCount)
                        .tag(SidebarDestination.album(fav.albumId))
                }
            } header: {
                sidebarSectionTitle("图库")
            }

            if !categoryAlbums.isEmpty {
                Section(isExpanded: $isCategoriesExpanded) {
                    ForEach(categoryAlbums) { album in
                        sidebarItem(title: album.title, symbol: album.systemSymbol, count: album.assetCount)
                            .tag(SidebarDestination.album(album.albumId))
                    }
                } header: {
                    sidebarSectionTitle("分类")
                }
            }

            Section(isExpanded: $isAlbumsExpanded) {
                if store.userAlbums.isEmpty {
                    Text("点击右侧 + 新建相簿")
                        .font(POTagsTheme.fontCaption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 2)
                } else {
                    ForEach(store.userAlbums) { album in
                        sidebarItem(title: album.title, symbol: album.systemSymbol, count: album.assetCount)
                            .tag(SidebarDestination.album(album.albumId))
                            .dropDestination(for: URL.self) { droppedURLs, _ in
                                let resolved = store.resolveAssetIdsForDroppedURLs(droppedURLs)
                                guard !resolved.isEmpty else { return false }
                                Task { await store.addAssets(resolved, toAlbum: album.albumId) }
                                return true
                            }
                            .contextMenu {
                                Button("重命名...") {
                                    renameAlbumText = album.title
                                    renamingAlbum = album
                                }
                                Button("核查原片备份…", systemImage: LibraryTool.audit.symbol) {
                                    store.selectDestination(.album(album.albumId))
                                    store.presentedLibraryTool = .audit
                                }
                                .disabled(!store.canPresentLibraryTool)
                                Button("导出此相簿...") {
                                    store.selectDestination(.album(album.albumId))
                                    store.exportInitialTab = 0
                                    store.showExportSheet = true
                                }
                                Divider()
                                Button("删除相簿", role: .destructive) {
                                    deletingAlbum = album
                                }
                            }
                    }
                }
            } header: {
                HStack(spacing: 6) {
                    sidebarSectionTitle("我的相簿")
                    Spacer()
                    AddAlbumHeaderButton {
                        store.addToAlbumTargetAssetIds = []
                        store.showNewAlbumSheet = true
                    }
                }
            }

            Section(isExpanded: $isUtilitiesExpanded) {
                ForEach(utilityAlbums) { album in
                    sidebarItem(title: album.title, symbol: album.systemSymbol, count: album.assetCount)
                        .tag(SidebarDestination.album(album.albumId))
                }

                SidebarVaultRow(vaultState: store.vaultState)
                    .tag(SidebarDestination.vault)

                Button { store.openTriage() } label: {
                    sidebarItem(title: "极速选片", symbol: "square.stack.3d.up", count: nil)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 6, fillWhenIdle: false))

                HStack(spacing: 10) {
                    Image(systemName: "gauge.with.dots.needle.33percent")
                        .font(POTagsTheme.iconMedium)
                        .frame(width: 22, alignment: .center)
                    Text("后台活动")
                        .font(POTagsTheme.fontSidebarItem)
                        .lineLimit(1)
                    Spacer()
                    SidebarActiveJobsCountBadge(jobsState: store.jobsState)
                }
                .padding(.vertical, 4.5)
                .tag(SidebarDestination.backgroundTasks)

                Button {
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                } label: {
                    sidebarItem(title: "设置", symbol: "gearshape", count: nil)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 6, fillWhenIdle: false))
                .help("打开应用设置 (⌘,)")
            } header: {
                sidebarSectionTitle("实用工具")
            }
        }
            .listStyle(.sidebar)
            .nativeSoftVerticalEdgeBlur()
            .forceOverlayScrollbars()

            BackgroundTasksFooterRow(store: store)
                .frame(height: 58)

            SidebarLibrarySwitcherRow(store: store)
                .frame(height: 52)
        }
        .sheet(item: $renamingAlbum) { album in
            renameAlbumSheet(album)
        }
        .confirmationDialog(
            "删除相簿「\(deletingAlbum?.title ?? "")」？",
            isPresented: Binding(
                get: { deletingAlbum != nil },
                set: { if !$0 { deletingAlbum = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除相簿", role: .destructive) {
                if let album = deletingAlbum {
                    Task { await store.deleteUserAlbum(albumId: album.albumId) }
                }
                deletingAlbum = nil
            }
            Button("取消", role: .cancel) { deletingAlbum = nil }
        } message: {
            Text("仅移除相簿归类，绝不会删除或修改磁盘上的原始照片。")
        }
    }

    private func sidebarSectionTitle(_ title: String) -> some View {
        Text(title)
            .font(POTagsTheme.fontSidebarHeader)
            .foregroundStyle(.primary.opacity(0.90))
            .textCase(nil)
            .padding(.top, 6)
            .padding(.bottom, 3)
    }

    private func sidebarItem(title: String, symbol: String, count: Int?) -> some View {
        sidebarItem(title: title, symbol: symbol) {
            if let count, count > 0 { SidebarCountBadge(count: count) }
        }
    }

    private func sidebarItem<Trailing: View>(
        title: String,
        symbol: String,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(POTagsTheme.iconMedium)
                .frame(width: 22, alignment: .center)
            Text(title)
                .font(POTagsTheme.fontSidebarItem)
                .lineLimit(1)
            Spacer()
            trailing()
        }
        .padding(.vertical, 4.5)
    }

    private func renameAlbumSheet(_ album: AlbumSummary) -> some View {
        let trimmed = renameAlbumText.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 18) {
            Text("重命名相簿")
                .font(POTagsTheme.fontTitle3)

            TextField("相簿名称", text: $renameAlbumText)
                .textFieldStyle(.plain)
                .font(POTagsTheme.fontBody)
                .focused($isRenameFocused)
                .padding(12)
                .potagsFieldChrome(isFocused: isRenameFocused, cornerRadius: 12)

            HStack(spacing: 10) {
                Spacer()
                Button("取消") { renamingAlbum = nil }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .keyboardShortcut(.escape, modifiers: [])

                Button("保存") {
                    guard !trimmed.isEmpty, trimmed != album.title else { return }
                    renamingAlbum = nil
                    Task { await store.renameUserAlbum(albumId: album.albumId, newTitle: trimmed) }
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .keyboardShortcut(.return, modifiers: [])
                .disabled(trimmed.isEmpty || trimmed == album.title)
            }
        }
        .padding(24)
        .frame(width: 380)
        .task {
            await Task.yield()
            isRenameFocused = true
        }
    }
}

private struct AddAlbumHeaderButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(POTagsTheme.iconSmall)
        }
        .buttonStyle(GhostIconButtonStyle(size: 24))
        .help("新建相簿 (⌘⇧N)")
        .accessibilityLabel("新建相簿")
    }
}

/// 隔离的私密保险箱侧栏行：仅观察 `VaultState` 锁态与计数，零牵连整棵侧边栏重绘
private struct SidebarVaultRow: View {
    let vaultState: VaultState

    var body: some View {
        let isUnlocked = vaultState.isConfigured && !vaultState.isLocked
        HStack(spacing: 10) {
            Image(systemName: isUnlocked ? "lock.open" : "lock.fill")
                .font(POTagsTheme.iconMedium)
                .frame(width: 22, alignment: .center)
            Text("私密保险箱")
                .font(POTagsTheme.fontSidebarItem)
                .lineLimit(1)
            Spacer()
            SidebarCountBadge(count: vaultState.vaultedCount)
        }
        .padding(.vertical, 4.5)
    }
}

private struct SidebarCountBadge: View {
    let count: Int
    var body: some View {
        if count > 0 {
            Text("\(count)")
                .font(POTagsTheme.fontSidebarCount)
                .monospacedDigit()
                .numericRollTransition()
                .foregroundStyle(.secondary)
                .animation(POTagsTheme.springSelect, value: count)
        }
    }
}

private struct SidebarAllPhotosCount: View {
    let store: AppStore
    var body: some View { SidebarCountBadge(count: store.totalLibraryAssetCount) }
}

private struct SidebarPeopleCount: View {
    let store: AppStore
    var body: some View { SidebarCountBadge(count: store.people.count) }
}

private struct SidebarPlacesCount: View {
    let placesState: PlacesIndexState
    var body: some View { SidebarCountBadge(count: placesState.topPlaces.count) }
}

/// 隔离的后台任务活跃计数徽标：后台任务推进仅刷新这一个数字，绝不牵连整个侧边栏列表重绘
private struct SidebarActiveJobsCountBadge: View {
    let jobsState: JobsState
    var body: some View { SidebarCountBadge(count: jobsState.activeJobCount) }
}
