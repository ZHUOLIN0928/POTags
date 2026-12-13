import SwiftUI
import AppKit
import POTagsCore

/// 设置 -> 图库与存储分栏（图库命名、只读目录管理、合库/迁移入口、缓存上限与清理）
struct SettingsLibraryPane: View {
    @Bindable var store: AppStore
    @ViewState private var libraryNameDraft: String = ""
    @ViewState private var cacheUsageMB: Int = 0
    @ViewState private var showClearCacheConfirm: Bool = false
    @ViewState private var pendingRemoveRoot: WatchRootInfo?
    @ViewState private var isAddingFolder: Bool = false
    @ViewState private var feedbackMessage: String?
    @FocusState private var isNameFocused: Bool

    private let cacheBudgetOptions: [(label: String, mb: Int)] = [
        ("512 MB", 512),
        ("1 GB", 1024),
        ("2 GB", 2048),
        ("4 GB", 4096)
    ]

    var body: some View {
        @Bindable var prefs = store.preferences
        VStack(alignment: .leading, spacing: 18) {
            if let feedbackMessage {
                InlineFeedbackBanner(message: feedbackMessage, isError: false) {
                    self.feedbackMessage = nil
                }
            }

            SettingsGroupCard("当前图库") {
                HStack(spacing: 12) {
                    Text("图库名称")
                        .font(POTagsTheme.fontBody)
                    Spacer()
                    TextField("图库名称", text: $libraryNameDraft)
                        .textFieldStyle(.plain)
                        .font(POTagsTheme.fontBody)
                        .multilineTextAlignment(.trailing)
                        .focused($isNameFocused)
                        .frame(width: 220)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .potagsFieldChrome(isFocused: isNameFocused, cornerRadius: 8)
                        .onSubmit { commitLibraryName() }
                        .onChange(of: isNameFocused) { _, focused in
                            if !focused { commitLibraryName() }
                        }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("照片文件夹")
                        .font(POTagsTheme.fontCaptionSemibold)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                    Spacer()
                    Button {
                        if let picked = POTagsFormatters.pickDirectory(title: "添加照片文件夹") {
                            isAddingFolder = true
                            feedbackMessage = "正在扫描并添加「\(URL(fileURLWithPath: picked).lastPathComponent)」，请稍候..."
                            Task {
                                await store.mountNewReadOnlyDirectory(path: picked)
                                isAddingFolder = false
                                feedbackMessage = "已添加目录：\(URL(fileURLWithPath: picked).lastPathComponent)"
                            }
                        }
                    } label: {
                        Label(isAddingFolder ? "正在添加..." : "添加文件夹", systemImage: isAddingFolder ? "hourglass" : "folder.badge.plus")
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .disabled(isAddingFolder)
                }

                if store.watchRoots.isEmpty {
                    Text("尚未添加照片文件夹")
                        .font(POTagsTheme.fontBody)
                        .foregroundStyle(.secondary)
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .quietSurfaceCard(cornerRadius: 14)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(store.watchRoots.enumerated()), id: \.element.id) { idx, root in
                            if idx > 0 { SettingsRowDivider() }
                            watchRootRow(root)
                        }
                    }
                    .quietSurfaceCard(cornerRadius: 14)
                }
            }

            SettingsGroupCard("图库管理") {
                SettingsActionRow(title: "切换与管理多资源库", buttonTitle: "打开管理器") {
                    store.showLibraryManagerSheet = true
                    SettingsWindowView.bringMainWindowToFront()
                }
                SettingsRowDivider()
                SettingsActionRow(title: "合并与拆分图库", buttonTitle: "管理") {
                    store.showMergeSheet = true
                    SettingsWindowView.bringMainWindowToFront()
                }
                SettingsRowDivider()
                SettingsActionRow(title: "迁移与重映射", buttonTitle: "打开") {
                    store.showRemapSheet = true
                    SettingsWindowView.bringMainWindowToFront()
                }
                SettingsRowDivider()
                SettingsPlaceholderToggleRow(title: "多设备索引同步")
            }

            SettingsGroupCard("存储与缓存") {
                Button {
                    if let picked = POTagsFormatters.pickDirectory(
                        title: "选择扩展存储位置",
                        initialPath: store.preferences.externalModelDir
                    ) {
                        store.preferences.externalModelDir = picked
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text("扩展存放位置")
                            .font(POTagsTheme.fontBody)
                        Spacer()
                        Text(POTagsFormatters.shortPathDisplay(store.preferences.externalModelDir))
                            .font(POTagsTheme.fontSubheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.right")
                            .font(POTagsTheme.iconSmall)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 0, fillWhenIdle: false))
                .help(store.preferences.externalModelDir)

                SettingsRowDivider()
                SettingsPickerRow(
                    title: "缓存上限",
                    selection: $prefs.cacheBudgetMB,
                    options: cacheBudgetOptions.map { LiquidGlassMenuOption(title: $0.label, value: $0.mb) }
                )
                SettingsRowDivider()
                HStack {
                    Text("已用空间")
                        .font(POTagsTheme.fontBody)
                    Spacer()
                    Text("\(cacheUsageMB) MB")
                        .font(POTagsTheme.fontSubheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 8)
                    Button("清理") {
                        showClearCacheConfirm = true
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .disabled(cacheUsageMB == 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .onAppear {
            libraryNameDraft = store.activeLibraryName
            cacheUsageMB = ThumbnailCache.shared.diskCacheUsageMB()
        }
        .confirmationDialog("清理全部缩略图缓存？", isPresented: $showClearCacheConfirm, titleVisibility: .visible) {
            Button("清理缓存", role: .destructive) {
                ThumbnailCache.shared.clearAll()
                cacheUsageMB = 0
                feedbackMessage = "已清理缩略图缓存"
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("浏览照片时将按需重新生成，不影响原图与索引。")
        }
        .confirmationDialog(
            "移出目录「\(pendingRemoveRoot?.displayName ?? "")」？",
            isPresented: Binding(
                get: { pendingRemoveRoot != nil },
                set: { if !$0 { pendingRemoveRoot = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("移出", role: .destructive) {
                if let root = pendingRemoveRoot {
                    Task {
                        await store.removeWatchRoot(rootId: root.rootId)
                        feedbackMessage = "已移出目录「\(root.displayName)」"
                    }
                }
                pendingRemoveRoot = nil
            }
            Button("取消", role: .cancel) { pendingRemoveRoot = nil }
        } message: {
            Text("仅从索引中移出，不会删除磁盘上的原始照片。")
        }
    }

    private func commitLibraryName() {
        let trimmed = libraryNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != store.activeLibraryName else {
            libraryNameDraft = store.activeLibraryName
            return
        }
        store.activeLibraryName = trimmed
    }

    private func watchRootRow(_ root: WatchRootInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: root.isOnline ? "externaldrive" : "externaldrive.badge.minus")
                .font(POTagsTheme.iconMedium)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(root.displayName)
                    .font(POTagsTheme.fontBodyMedium)
                Text("\(root.assetCount) 项 · \(root.isOnline ? "在线" : "离线")")
                    .font(POTagsTheme.fontCaption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: root.absPath)
            } label: {
                Image(systemName: "folder")
                    .font(POTagsTheme.iconSmall)
            }
            .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
            .help("在访达中打开")

            Button {
                pendingRemoveRoot = root
            } label: {
                Image(systemName: "trash")
                    .font(POTagsTheme.iconSmall)
                    .foregroundStyle(Color.red)
            }
            .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
            .help("移出索引")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .help(root.absPath)
    }
}
