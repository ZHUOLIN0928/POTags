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
    @Bindable var store: AppStore

    let isStartupRecovery: Bool

    @ViewState private var health = LibraryHealthSnapshot()
    @ViewState private var refreshID = 0
    @ViewState private var selectedDbDir: String?
    @ViewState private var isCreatingNew: Bool = false
    @ViewState private var bannerMessage: String?
    @ViewState private var bannerIsError: Bool = false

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
        VStack(spacing: 0) {
            if let issue = store.startupLibraryIssue, isStartupRecovery {
                InlineFeedbackBanner(message: issue, isError: true)
                    .padding(.horizontal, 18)
                    .padding(.top, 16)
                    .padding(.bottom, 8)
            } else if let bannerMessage {
                InlineFeedbackBanner(message: bannerMessage, isError: bannerIsError) {
                    self.bannerMessage = nil
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)
                .padding(.bottom, 6)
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
        .frame(
            minWidth: isStartupRecovery ? 820 : 860,
            minHeight: isStartupRecovery ? 540 : 580
        )
        .frame(
            width: isStartupRecovery ? nil : 900,
            height: isStartupRecovery ? nil : 600
        )
        .task(id: request) { await health.refresh(request) }
        .onReceive(workspace.publisher(for: NSWorkspace.didMountNotification)) { _ in refreshID &+= 1 }
        .onReceive(workspace.publisher(for: NSWorkspace.didUnmountNotification)) { _ in refreshID &+= 1 }
        .onAppear {
            store.knownLibraries = store.libraryRegistry.loadRecords()
            if selectedDbDir == nil {
                selectedDbDir = store.activeLibraryDbDir
            }
            if store.knownLibraries.isEmpty {
                isCreatingNew = true
            }
        }
    }

    private var leftSidebarPane: some View {
        let selectedID = selectedRecord?.id
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("资源库")
                    .font(POTagsTheme.fontBodyStrong)
                Spacer()
                Button { refreshID &+= 1 } label: {
                    Image(systemName: "arrow.clockwise").font(POTagsTheme.iconSmall)
                }
                .buttonStyle(GhostIconButtonStyle(size: 26))
                .accessibilityLabel("刷新资源库状态")
                .help("刷新资源库状态")
                if !isStartupRecovery {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(POTagsTheme.iconSmall)
                    }
                    .buttonStyle(GhostIconButtonStyle(size: 26))
                    .keyboardShortcut(.escape, modifiers: [])
                    .help("关闭资源库管理器")
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 16)

            ScrollView {
                LazyVStack(spacing: 6) {
                    if store.knownLibraries.isEmpty {
                        Text("暂无已保存的资源库")
                            .font(POTagsTheme.fontFootnote)
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(store.knownLibraries) { rec in
                            libraryListRow(rec, isSelected: !isCreatingNew && selectedID == rec.id)
                        }
                    }
                }
                .padding(.horizontal, 10)
            }

            Divider().opacity(0.45)

            VStack(spacing: 8) {
                Button {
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

    private func libraryListRow(_ rec: KnownLibraryRecord, isSelected: Bool) -> some View {
        let stdRec = POTagsDaemonPaths.standardizeDirectory(rec.dbDir)
        let stdActive = POTagsDaemonPaths.standardizeDirectory(store.activeLibraryDbDir)
        let isActive = stdRec == stdActive && store.launchPhase == .workspace
        let status = health.statuses[rec.dbDir]
        let dotColor: Color = {
            switch status {
            case nil: return .secondary
            case .healthy: return .green
            case .volumeOffline: return .orange
            case .directoryMissing, .databaseMissing: return .red
            }
        }()

        return Button {
            isCreatingNew = false
            selectedDbDir = rec.dbDir
        } label: {
            HStack(spacing: 9) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(rec.name)
                            .font(POTagsTheme.fontSubheadlineMedium)
                            .lineLimit(1)
                        if isActive {
                            Text("当前")
                                .font(POTagsTheme.fontMicro)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(status?.isHealthy == false ? (status?.badgeTitle ?? "") : POTagsFormatters.shortPathDisplay(rec.dbDir))
                        .font(POTagsTheme.fontFootnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10, isSelected: isSelected, fillWhenIdle: false))
        .help(rec.dbDir)
        .accessibilityValue(status?.badgeTitle ?? "正在检查")
    }

    @ViewBuilder
    private var rightDetailPane: some View {
        if isCreatingNew {
            LibraryManagerCreatePane(
                store: store,
                onCancel: {
                    if !store.knownLibraries.isEmpty {
                        isCreatingNew = false
                    }
                },
                onCreated: {
                    isCreatingNew = false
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
                onSwitchAndOpen: {
                    Task {
                        let err = await store.openExistingLibrary(dbDir: rec.dbDir, fallbackName: rec.name)
                        if let err {
                            bannerIsError = true
                            bannerMessage = err
                        } else if !isStartupRecovery {
                            dismiss()
                        }
                    }
                },
                onRemoveFromList: {
                    store.removeLibraryFromRegistry(dbDir: rec.dbDir)
                    selectedDbDir = store.knownLibraries.first?.dbDir
                    if store.knownLibraries.isEmpty {
                        isCreatingNew = true
                    }
                }
            )
            .id(rec.dbDir)
        } else if selectedRecord != nil {
            ProgressView("正在检查资源库")
        } else {
            POTagsEmptyStateView(
                symbol: "books.vertical",
                title: "选择或新建一个资源库",
                subtitle: "你可以新建独立资源库，或选择任意包含 potags.sqlite 的已有目录直接恢复打开。",
                primaryActionTitle: "新建资源库",
                primaryAction: { isCreatingNew = true },
                secondaryActionTitle: "打开已有目录",
                secondaryAction: { pickAndOpenExistingLibrary() }
            )
        }
    }

    private func pickAndOpenExistingLibrary() {
        guard let picked = POTagsFormatters.pickDirectory(
            title: "选择包含 potags.sqlite 的资源库目录",
            initialPath: POTagsFormatters.defaultLibraryDirectory()
        ) else { return }

        Task {
            let err = await store.openExistingLibrary(dbDir: picked)
            if let err {
                bannerIsError = true
                bannerMessage = "无法打开所选目录：\(err)"
            } else {
                selectedDbDir = picked
                isCreatingNew = false
                if !isStartupRecovery { dismiss() }
            }
        }
    }
}
