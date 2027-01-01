import SwiftUI
import AppKit
import Combine
import POTagsCore

/// 仿 Obsidian 资源库管理器（支持 Sheet 弹出切换与启动失联全窗口兜底恢复）：
/// - 左栏：已记录的资源库清单（含实时健康状态灯）+ 新建/打开已有/导入重映射入口；
/// - 右栏：选中资源库详情（含已链接的原文件目录 Watch Roots 与增量扫描/移除链接）或新建表单。
public struct LibraryManagerSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @Bindable var store: AppStore

    let isStartupRecovery: Bool

    @ViewState private var health = LibraryHealthSnapshot()
    @ViewState private var refreshID = 0
    @ViewState private var selectedDbDir: String?
    @ViewState private var isCreatingNew: Bool = false
    @ViewState private var draftNewName: String = "我的资源库"
    @ViewState private var pendingClearRecord: KnownLibraryRecord?
    @ViewState private var showRenamePopover: Bool = false
    @ViewState private var draftRename: String = ""
    @ViewState private var toastMessage: String?
    @ViewState private var toastIsError: Bool = false
    @ViewState private var toastDismissTask: Task<Void, Never>?

    public init(store: AppStore, isStartupRecovery: Bool = false) {
        self.store = store
        self.isStartupRecovery = isStartupRecovery
    }

    private var selectedRecord: KnownLibraryRecord? {
        if let dir = selectedDbDir,
           let hit = store.knownLibraries.first(where: {
               POTagsDaemonPaths.standardizeDirectory($0.dbDir) == POTagsDaemonPaths.standardizeDirectory(dir)
           }) {
            return hit
        }
        return store.knownLibraries.first
    }

    public var body: some View {
        let request = LibraryHealthSnapshot.Request(paths: store.knownLibraries.map(\.dbDir), refreshID: refreshID)
        let workspace = NSWorkspace.shared.notificationCenter
        ZStack(alignment: .topTrailing) {
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    if let issue = store.startupLibraryIssue, isStartupRecovery {
                        InlineFeedbackBanner(message: issue, isError: true)
                            .padding(.horizontal, 18)
                            .padding(.top, 16)
                            .padding(.bottom, 8)
                    }

                    HStack(spacing: 0) {
                        leftSidebarPane
                            .frame(width: 264)
                            .background(POTagsTheme.surface(for: colorScheme))

                        Divider()

                        rightDetailPane
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(POTagsTheme.canvas(for: colorScheme))
                    }
                }

                if let toastMessage {
                    sheetToastCapsule(message: toastMessage, isError: toastIsError)
                        .padding(.bottom, 18)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }

            if !isStartupRecovery {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(POTagsTheme.iconSmall)
                }
                .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
                .keyboardShortcut(.escape, modifiers: [])
                .help("关闭资源库管理器")
                .accessibilityLabel("关闭")
                .padding(.top, 18)
                .padding(.trailing, 18)
            }
        }
        .animation(POTagsTheme.springQuickFade, value: toastMessage)
        .confirmationDialog(
            "清空「\(pendingClearRecord?.name ?? "")」的全部索引？",
            isPresented: Binding(get: { pendingClearRecord != nil }, set: { if !$0 { pendingClearRecord = nil } }),
            titleVisibility: .visible
        ) {
            Button("清空索引", role: .destructive) {
                if let target = pendingClearRecord { performClearIndex(for: target) }
                pendingClearRecord = nil
            }
            Button("取消", role: .cancel) { pendingClearRecord = nil }
        } message: {
            Text("将清空该资源库的索引记录并重置后台任务，绝不会删除或改动磁盘原图。")
        }
        .frame(minWidth: isStartupRecovery ? 820 : 860, minHeight: isStartupRecovery ? 540 : 580)
        .frame(width: isStartupRecovery ? nil : 900, height: isStartupRecovery ? nil : 600)
        .task(id: request) { await health.refresh(request) }
        .onReceive(workspace.publisher(for: NSWorkspace.didMountNotification)) { _ in refreshID &+= 1 }
        .onReceive(workspace.publisher(for: NSWorkspace.didUnmountNotification)) { _ in refreshID &+= 1 }
        .onAppear {
            store.knownLibraries = store.libraryRegistry.loadRecords()
            if selectedDbDir == nil { selectedDbDir = store.activeLibraryDbDir }
            if store.knownLibraries.isEmpty { isCreatingNew = true }
        }
    }

    private var leftSidebarPane: some View {
        let selectedID = selectedRecord?.id
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("资源库")
                    .font(POTagsTheme.fontTitle2)
                Spacer()
                Button { refreshID &+= 1 } label: {
                    Image(systemName: "arrow.clockwise").font(POTagsTheme.iconSmall)
                }
                .buttonStyle(GhostIconButtonStyle(size: 26))
                .accessibilityLabel("刷新资源库状态")
                .help("刷新资源库状态")
                Button {
                    draftRename = selectedRecord?.name ?? store.activeLibraryName
                    showRenamePopover = true
                } label: {
                    Image(systemName: "pencil").font(POTagsTheme.iconSmall)
                }
                .buttonStyle(GhostIconButtonStyle(size: 26))
                .disabled(!isSelectedRecordActive)
                .accessibilityLabel("重命名当前资源库")
                .help("重命名当前资源库")
                .popover(isPresented: $showRenamePopover, arrowEdge: .bottom) { renamePopoverContent }
            }
            .padding(.horizontal, 14)
            .padding(.top, 18)

            ScrollView {
                LazyVStack(spacing: 6) {
                    if isCreatingNew {
                        LibraryManagerDraftSidebarRow(draftName: draftNewName)
                    }
                    if store.knownLibraries.isEmpty && !isCreatingNew {
                        Text("暂无已保存的资源库")
                            .font(POTagsTheme.fontFootnote)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(store.knownLibraries) { rec in
                            let stdRec = POTagsDaemonPaths.standardizeDirectory(rec.dbDir)
                            let stdActive = POTagsDaemonPaths.standardizeDirectory(store.activeLibraryDbDir)
                            LibraryManagerSidebarRow(
                                record: rec,
                                isSelected: !isCreatingNew && selectedID == rec.id,
                                isActive: stdRec == stdActive && store.launchPhase == .workspace,
                                status: health.statuses[rec.dbDir],
                                onSelect: { isCreatingNew = false; selectedDbDir = rec.dbDir },
                                onClearIndex: { pendingClearRecord = rec },
                                onRemove: {
                                    store.removeLibraryFromRegistry(dbDir: rec.dbDir)
                                    selectedDbDir = store.knownLibraries.first?.dbDir
                                    if store.knownLibraries.isEmpty { isCreatingNew = true }
                                }
                            )
                        }
                    }
                }
                .padding(.horizontal, 10)
            }

            Divider().opacity(0.45)

            VStack(spacing: 8) {
                Button {
                    draftNewName = "我的资源库"
                    isCreatingNew = true
                } label: {
                    Label("新建资源库", systemImage: "plus.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryActionButtonStyle())

                Button {
                    pickAndOpenExistingLibrary()
                } label: {
                    Label("打开已有资源库", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(QuietSecondaryButtonStyle())

                Button {
                    if !isStartupRecovery { dismiss() }
                    store.showRemapSheet = true
                } label: {
                    Label("导入迁移包", systemImage: "arrow.triangle.2.circlepath")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(QuietSecondaryButtonStyle())
            }
            .padding(12)
        }
    }

    private var isSelectedRecordActive: Bool {
        selectedRecord.map {
            store.launchPhase == .workspace
                && POTagsDaemonPaths.standardizeDirectory($0.dbDir) == POTagsDaemonPaths.standardizeDirectory(store.activeLibraryDbDir)
        } ?? false
    }

    private var renamePopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("重命名资源库").font(POTagsTheme.fontBodyStrong)
            TextField("输入资源库名称", text: $draftRename).textFieldStyle(.roundedBorder).onSubmit { performRenameActiveLibrary() }
            HStack {
                Spacer()
                Button("取消") { showRenamePopover = false }.buttonStyle(QuietSecondaryButtonStyle())
                Button("保存") { performRenameActiveLibrary() }.buttonStyle(PrimaryActionButtonStyle())
            }
        }
        .padding(14).frame(width: 260)
    }

    private func performRenameActiveLibrary() {
        let trimmed = draftRename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128 else {
            return presentSheetToast("资源库名称不能为空且不超过 128 个字符", isError: true)
        }
        showRenamePopover = false
        Task {
            guard store.dataSourceMode == .unixSocketRPC || (store.rpcConnected && store.daemonBridge.daemonLibraryId != nil) else {
                store.activeLibraryName = trimmed; store.persistActiveLibrarySnapshotToRegistry()
                return presentSheetToast("已重命名为「\(trimmed)」", isError: false)
            }
            do {
                let renamed = try await store.rpcBackend.libraryRename(LibraryRenameParams(libraryId: store.effectiveDaemonLibraryId ?? store.activeLibraryId, name: trimmed))
                store.activeLibraryName = renamed.name; store.persistActiveLibrarySnapshotToRegistry(); refreshID &+= 1
                presentSheetToast("已重命名为「\(renamed.name)」", isError: false)
            } catch { presentSheetToast("重命名失败：\(error.localizedDescription)", isError: true) }
        }
    }

    private func performClearIndex(for rec: KnownLibraryRecord) {
        Task {
            let stdRec = POTagsDaemonPaths.standardizeDirectory(rec.dbDir)
            let stdActive = POTagsDaemonPaths.standardizeDirectory(store.activeLibraryDbDir)
            if stdRec != stdActive {
                if let err = await store.openExistingLibrary(dbDir: rec.dbDir, fallbackName: rec.name) {
                    presentSheetToast("无法切换到资源库：\(err)", isError: true)
                    return
                }
            }
            let outcome = await store.clearActiveLibraryIndex()
            switch outcome {
            case .success(let msg):
                refreshID &+= 1
                presentSheetToast(msg, isError: false)
            case .failure(let err):
                presentSheetToast(err.localizedDescription, isError: true)
            }
        }
    }

    @ViewBuilder
    private var rightDetailPane: some View {
        if isCreatingNew {
            LibraryManagerCreatePane(
                store: store,
                name: $draftNewName,
                reserveCloseButtonSpace: !isStartupRecovery,
                onCancel: {
                    if !store.knownLibraries.isEmpty {
                        isCreatingNew = false
                    }
                },
                onCreated: { newDbDir in
                    selectedDbDir = newDbDir
                    isCreatingNew = false
                    refreshID &+= 1
                    if !isStartupRecovery { dismiss() }
                }
            )
        } else if let rec = selectedRecord, let status = health.statuses[rec.dbDir] {
            let isActive = POTagsDaemonPaths.standardizeDirectory(rec.dbDir)
                == POTagsDaemonPaths.standardizeDirectory(store.activeLibraryDbDir)
            LibraryManagerDetailPane(
                store: store,
                record: rec,
                health: status,
                isActiveLibrary: isActive,
                reserveCloseButtonSpace: !isStartupRecovery,
                onSwitchAndOpen: {
                    Task {
                        let err = await store.openExistingLibrary(dbDir: rec.dbDir, fallbackName: rec.name)
                        if let err {
                            presentSheetToast(err, isError: true)
                        } else if !isStartupRecovery {
                            dismiss()
                        }
                    }
                },
                onOpenInNewWindow: {
                    let stdDir = POTagsDaemonPaths.standardizeDirectory(rec.dbDir)
                    if LibraryWindowRegistry.shared.isOpenInPrimaryWindow(dbDir: stdDir) {
                        presentSheetToast("该资源库已在当前窗口打开", isError: false)
                    } else {
                        openWindow(id: "library", value: stdDir)
                        if !isStartupRecovery { dismiss() }
                    }
                },
                onRemoveFromList: {
                    store.removeLibraryFromRegistry(dbDir: rec.dbDir)
                    selectedDbDir = store.knownLibraries.first?.dbDir
                    if store.knownLibraries.isEmpty { isCreatingNew = true }
                },
                onShowToast: { msg, isErr in presentSheetToast(msg, isError: isErr) }
            )
            .id(rec.dbDir)
        } else if selectedRecord != nil {
            ProgressView("正在检查资源库")
        } else {
            POTagsEmptyStateView(
                symbol: "books.vertical",
                title: "选择或新建一个资源库",
                subtitle: "",
                primaryActionTitle: "新建资源库",
                primaryAction: { isCreatingNew = true },
                secondaryActionTitle: "打开已有目录",
                secondaryAction: { pickAndOpenExistingLibrary() }
            )
        }
    }

    private func presentSheetToast(_ message: String, isError: Bool) {
        toastDismissTask?.cancel()
        toastIsError = isError
        toastMessage = message
        toastDismissTask = Task {
            do { try await Task.sleep(for: .milliseconds(2600)) } catch { return }
            toastMessage = nil
        }
    }

    private func sheetToastCapsule(message: String, isError: Bool) -> some View {
        Button {
            toastDismissTask?.cancel()
            toastMessage = nil
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                    .font(POTagsTheme.iconRegular)
                    .foregroundStyle(isError ? Color.red : Color.green)
                Text(message)
                    .font(POTagsTheme.fontSubheadlineMedium)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
        .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
    }

    private func pickAndOpenExistingLibrary() {
        guard let picked = POTagsFormatters.pickDirectory(
            title: "选择已有资源库目录",
            initialPath: POTagsFormatters.defaultLibraryDirectory()
        ) else { return }

        Task {
            let err = await store.openExistingLibrary(dbDir: picked)
            if let err {
                presentSheetToast("无法打开所选目录：\(err)", isError: true)
            } else {
                selectedDbDir = picked
                isCreatingNew = false
                if !isStartupRecovery { dismiss() }
            }
        }
    }
}
