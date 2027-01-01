import SwiftUI
import AppKit
import POTagsCore

/// 设置 -> 统一资源库分栏：集成多资源库切换/新建、当前资源库命名、照片文件夹、整理迁移与缓存管理
struct SettingsLibraryPane: View {
    @Bindable var store: AppStore

    @ViewState private var libraryNameDraft: String = ""
    @ViewState private var cacheUsageMB: Int = 0
    @ViewState private var showClearCacheConfirm: Bool = false
    @ViewState private var showClearIndexConfirm: Bool = false
    @ViewState private var isClearingIndex: Bool = false
    @ViewState private var isRenamingLibrary: Bool = false
    @ViewState private var pendingRemoveRoot: WatchRootInfo?
    @ViewState private var pendingAddPaths: [String] = []
    @ViewState private var removingRootIds: Set<String> = []
    @ViewState private var feedbackMessage: String?
    @ViewState private var feedbackIsError: Bool = false
    @FocusState private var isNameFocused: Bool

    private let cacheBudgetOptions: [(label: String, mb: Int)] = [
        ("512 MB", 512), ("1 GB", 1024), ("2 GB", 2048), ("4 GB", 4096)
    ]

    var body: some View {
        @Bindable var prefs = store.preferences
        VStack(alignment: .leading, spacing: 18) {
            if let feedbackMessage {
                InlineFeedbackBanner(message: feedbackMessage, isError: feedbackIsError) {
                    self.feedbackMessage = nil
                }
            }

            SettingsLibrariesSection(
                store: store,
                onLibraryActivated: { newName in libraryNameDraft = newName },
                onFeedback: { msg, isErr in showFeedback(msg, isError: isErr) }
            )

            SettingsGroupCard("当前资源库") {
                HStack(spacing: 12) {
                    Text("资源库名称").font(POTagsTheme.fontBody)
                    Spacer()
                    TextField("资源库名称", text: $libraryNameDraft)
                        .textFieldStyle(.plain)
                        .font(POTagsTheme.fontBody)
                        .multilineTextAlignment(.trailing)
                        .focused($isNameFocused)
                        .frame(width: 220)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .potagsFieldChrome(isFocused: isNameFocused, cornerRadius: 8)
                        .disabled(isRenamingLibrary)
                        .onSubmit { commitLibraryName() }
                        .onChange(of: isNameFocused) { _, focused in if !focused { commitLibraryName() } }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }

            watchRootsSection

            SettingsGroupCard("整理与迁移") {
                SettingsActionRow(title: "合并与拆分资源库", buttonTitle: "管理") {
                    store.showMergeSheet = true
                    SettingsWindowView.bringMainWindowToFront()
                }
                SettingsRowDivider()
                SettingsActionRow(title: "迁移与路径调整", buttonTitle: "打开") {
                    store.showRemapSheet = true
                    SettingsWindowView.bringMainWindowToFront()
                }
                SettingsRowDivider()
                HStack(spacing: 12) {
                    Text("清空当前资源库索引").font(POTagsTheme.fontBody)
                    Spacer()
                    if isClearingIndex { ProgressView().controlSize(.small) }
                    Button("清空索引", role: .destructive) { showClearIndexConfirm = true }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        .foregroundStyle(Color.red)
                        .disabled(isClearingIndex)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }

            SettingsGroupCard("存储与缓存") {
                Button {
                    if let picked = POTagsFormatters.pickDirectory(
                        title: "选择扩展存储位置",
                        initialPath: store.preferences.externalModelDir
                    ) {
                        store.preferences.externalModelDir = picked
                        Task { await store.syncPerformanceConfigToDaemon() }
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text("扩展存放位置").font(POTagsTheme.fontBody)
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
                    Text("已用缓存（含离线缩略图）").font(POTagsTheme.fontBody)
                    Spacer()
                    Text("\(cacheUsageMB) MB")
                        .font(POTagsTheme.fontSubheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.trailing, 8)
                    Button("清理") { showClearCacheConfirm = true }
                        .buttonStyle(QuietSecondaryButtonStyle())
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .onAppear {
            store.knownLibraries = store.libraryRegistry.loadRecords()
            libraryNameDraft = store.activeLibraryName
            Task { cacheUsageMB = await store.computeCombinedCacheUsageMB() }
        }
        .confirmationDialog("清理全部缩略图缓存？", isPresented: $showClearCacheConfirm, titleVisibility: .visible) {
            Button("清理缓存", role: .destructive) {
                ThumbnailCache.shared.clearAll()
                Task { cacheUsageMB = await store.computeCombinedCacheUsageMB() }
                showFeedback("已清理内存与本地预览缓存", isError: false)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("浏览照片时将按需重新生成，不影响原图与整理记录。")
        }
        .confirmationDialog("清空当前资源库全部索引？", isPresented: $showClearIndexConfirm, titleVisibility: .visible) {
            Button("清空全部索引", role: .destructive) { performClearAllIndex() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅清空索引记录与缩略图缓存，绝不删除硬盘原片。")
        }
        .confirmationDialog(
            "移出目录「\(pendingRemoveRoot?.displayName ?? "")」？",
            isPresented: Binding(get: { pendingRemoveRoot != nil }, set: { if !$0 { pendingRemoveRoot = nil } }),
            titleVisibility: .visible
        ) {
            Button("移出", role: .destructive) {
                if let root = pendingRemoveRoot { performRemoveRoot(root) }
                pendingRemoveRoot = nil
            }
            Button("取消", role: .cancel) { pendingRemoveRoot = nil }
        } message: {
            Text("仅从当前资源库移出，不会删除磁盘上的原始照片。")
        }
    }

    private var watchRootsSection: some View {
        let visibleRoots = store.watchRoots.filter { !removingRootIds.contains($0.rootId) }
        let pendingRows = pendingAddPaths.filter { pending in
            let std = POTagsDaemonPaths.standardizeDirectory(pending)
            return !visibleRoots.contains { POTagsDaemonPaths.standardizeDirectory($0.absPath) == std }
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("照片文件夹")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                Spacer()
                Button {
                    if let picked = POTagsFormatters.pickDirectory(title: "添加照片文件夹") {
                        enqueueAddDirectory(picked)
                    }
                } label: {
                    Label("添加文件夹", systemImage: "folder.badge.plus")
                }
                .buttonStyle(QuietSecondaryButtonStyle())
            }
            if visibleRoots.isEmpty && pendingRows.isEmpty {
                Text("尚未添加照片文件夹")
                    .font(POTagsTheme.fontBody)
                    .foregroundStyle(.secondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .quietSurfaceCard(cornerRadius: 14)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(visibleRoots.enumerated()), id: \.element.id) { idx, root in
                        if idx > 0 { SettingsRowDivider() }
                        watchRootRow(root)
                    }
                    ForEach(Array(pendingRows.enumerated()), id: \.element) { idx, path in
                        if idx > 0 || !visibleRoots.isEmpty { SettingsRowDivider() }
                        pendingRootRow(path)
                    }
                }
                .quietSurfaceCard(cornerRadius: 14)
            }
        }
    }

    private func showFeedback(_ message: String, isError: Bool) {
        feedbackIsError = isError
        feedbackMessage = message
    }

    private func enqueueAddDirectory(_ path: String) {
        let std = POTagsDaemonPaths.standardizeDirectory(path)
        let name = URL(fileURLWithPath: path).lastPathComponent
        if store.watchRoots.contains(where: { POTagsDaemonPaths.standardizeDirectory($0.absPath) == std })
            || pendingAddPaths.contains(where: { POTagsDaemonPaths.standardizeDirectory($0) == std }) {
            return showFeedback("「\(name)」已在当前资源库中", isError: false)
        }
        pendingAddPaths.append(path)
        showFeedback("已在后台开始整理「\(name)」", isError: false)
        Task {
            let result = await store.mountNewReadOnlyDirectory(path: path)
            pendingAddPaths.removeAll { POTagsDaemonPaths.standardizeDirectory($0) == std }
            switch result {
            case .success(let msg): showFeedback(msg, isError: false)
            case .failure(let err): showFeedback("添加文件夹失败：\(err.localizedDescription)", isError: true)
            }
        }
    }

    private func performRemoveRoot(_ root: WatchRootInfo) {
        removingRootIds.insert(root.rootId)
        Task {
            let result = await store.unlinkWatchRootFromActiveLibrary(root: root)
            removingRootIds.remove(root.rootId)
            switch result {
            case .success: showFeedback("已移出文件夹「\(root.displayName)」", isError: false)
            case .failure(let err): showFeedback("移出失败：\(err.localizedDescription)", isError: true)
            }
        }
    }

    private func performClearAllIndex() {
        isClearingIndex = true
        Task {
            let result = await store.clearActiveLibraryIndex()
            isClearingIndex = false
            switch result {
            case .success(let msg):
                cacheUsageMB = 0
                pendingAddPaths.removeAll()
                removingRootIds.removeAll()
                showFeedback(msg, isError: false)
            case .failure(let err):
                showFeedback("清空索引失败：\(err.localizedDescription)", isError: true)
            }
        }
    }

    private func pendingRootRow(_ path: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(URL(fileURLWithPath: path).lastPathComponent).font(POTagsTheme.fontBodyMedium)
                Text("正在登记并后台整理…").font(POTagsTheme.fontCaption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .help(path)
    }

    private func commitLibraryName() {
        guard !isRenamingLibrary else { return }
        let trimmed = libraryNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != store.activeLibraryName else {
            libraryNameDraft = store.activeLibraryName
            return
        }
        guard trimmed.count <= 128 else {
            libraryNameDraft = store.activeLibraryName
            return showFeedback("资源库名称不能超过 128 个字符", isError: true)
        }
        guard store.dataSourceMode == .unixSocketRPC || (store.rpcConnected && store.daemonBridge.daemonLibraryId != nil) else {
            store.activeLibraryName = trimmed
            store.persistActiveLibrarySnapshotToRegistry()
            return showFeedback("已重命名为「\(trimmed)」", isError: false)
        }
        isRenamingLibrary = true
        let libId = store.effectiveDaemonLibraryId ?? store.activeLibraryId
        Task {
            defer { isRenamingLibrary = false }
            do {
                let renamed = try await store.rpcBackend.libraryRename(LibraryRenameParams(libraryId: libId, name: trimmed))
                store.activeLibraryName = renamed.name
                libraryNameDraft = renamed.name
                store.persistActiveLibrarySnapshotToRegistry()
                showFeedback("已重命名为「\(renamed.name)」", isError: false)
            } catch {
                libraryNameDraft = store.activeLibraryName
                showFeedback("重命名失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    private func watchRootRow(_ root: WatchRootInfo) -> some View {
        HStack(spacing: 10) {
            Image(systemName: root.isOnline ? "externaldrive" : "externaldrive.badge.minus")
                .font(POTagsTheme.iconMedium)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(root.displayName).font(POTagsTheme.fontBodyMedium)
                Text("\(root.assetCount) 项 · \(root.isOnline ? "在线" : "离线")")
                    .font(POTagsTheme.fontCaption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: root.absPath)
            } label: {
                Image(systemName: "folder").font(POTagsTheme.iconSmall)
            }
            .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
            .help("在访达中打开")

            Button {
                pendingRemoveRoot = root
            } label: {
                Image(systemName: "trash").font(POTagsTheme.iconSmall).foregroundStyle(Color.red)
            }
            .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
            .help("移出索引")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .help(root.absPath)
    }
}
