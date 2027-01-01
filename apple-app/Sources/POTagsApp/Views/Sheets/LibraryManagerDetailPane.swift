import SwiftUI
import AppKit
import POTagsCore

/// 资源库管理器右侧详情页：展示库状态、引擎日志入口与「原图文件夹」
struct LibraryManagerDetailPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore

    let record: KnownLibraryRecord
    let health: LibraryHealthStatus
    let isActiveLibrary: Bool
    var reserveCloseButtonSpace: Bool = false
    let onSwitchAndOpen: () -> Void
    let onOpenInNewWindow: () -> Void
    let onRemoveFromList: () -> Void
    let onShowToast: (String, Bool) -> Void

    @ViewState private var roots: [WatchRootInfo] = []
    @ViewState private var isLoadingRoots: Bool = false
    @ViewState private var isLinkingFolder: Bool = false
    @ViewState private var rescanningRootId: String?
    @ViewState private var pendingUnlinkRoot: WatchRootInfo?
    @ViewState private var showRemoveLibConfirm: Bool = false
    @ViewState private var showLogSheet: Bool = false

    var body: some View {
        let daemonErr = isActiveLibrary ? store.daemonBridge.lastDaemonError : nil

        VStack(alignment: .leading, spacing: 16) {
            headerSection(health: health)

            if !health.isHealthy {
                InlineFeedbackBanner(message: health.detailMessage, isError: true)
            } else if let daemonErr {
                daemonErrorCard(daemonErr)
            } else if isActiveLibrary {
                daemonStatusStrip
            }

            watchRootsSection(health: health)
        }
        .padding(22)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task(id: record.dbDir) {
            await reloadRoots()
        }
        .sheet(isPresented: $showLogSheet) {
            LibraryManagerLogView(dbDir: record.dbDir)
        }
        .confirmationDialog(
            "移除目录链接「\(pendingUnlinkRoot?.displayName ?? "")」？",
            isPresented: Binding(
                get: { pendingUnlinkRoot != nil },
                set: { if !$0 { pendingUnlinkRoot = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("移除链接", role: .destructive) {
                if let target = pendingUnlinkRoot {
                    performUnlink(root: target)
                }
                pendingUnlinkRoot = nil
            }
            Button("取消", role: .cancel) { pendingUnlinkRoot = nil }
        } message: {
            Text("仅从资源库索引卸载监听目录，绝不会删除或修改磁盘上的原始照片与视频。")
        }
        .confirmationDialog(
            "从资源库清单移除「\(record.name)」？",
            isPresented: $showRemoveLibConfirm,
            titleVisibility: .visible
        ) {
            Button("从清单移除", role: .destructive) { onRemoveFromList() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅从最近打开清单中移除记录，不会删除磁盘文件。")
        }
    }

    private func headerSection(health: LibraryHealthStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                LibraryIconPickerButton(selectedSymbol: record.resolvedIconSymbol, size: 34) { symbol in
                    store.updateLibraryIcon(dbDir: record.dbDir, iconSymbol: symbol)
                }
                Text(record.name)
                    .font(POTagsTheme.fontTitle2)
                    .lineLimit(1)
                healthBadge(health)
                Spacer()
                if isActiveLibrary && store.launchPhase == .workspace {
                    Text("当前已打开")
                        .font(POTagsTheme.fontCaptionSemibold)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
                } else {
                    Button {
                        onOpenInNewWindow()
                    } label: {
                        Label("新窗口打开", systemImage: "macwindow.badge.plus")
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .disabled(!health.isHealthy)

                    Button("切换并打开") { onSwitchAndOpen() }
                        .buttonStyle(PrimaryActionButtonStyle())
                        .disabled(!health.isHealthy)
                }
            }
            .padding(.trailing, reserveCloseButtonSpace ? 36 : 0)

            HStack(spacing: 8) {
                Image(systemName: "internaldrive")
                    .font(POTagsTheme.iconSmall)
                    .foregroundStyle(.secondary)
                Text(record.dbDir)
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(record.dbDir)
                Spacer()
                Button {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: record.dbDir)
                } label: {
                    Label("访达", systemImage: "folder")
                }
                .buttonStyle(QuietSecondaryButtonStyle())
                .disabled(!health.isHealthy && health != .databaseMissing)

                Button {
                    showLogSheet = true
                } label: {
                    Label("日志", systemImage: "doc.text")
                }
                .buttonStyle(QuietSecondaryButtonStyle())

                Button {
                    showRemoveLibConfirm = true
                } label: {
                    Label("从列表移除", systemImage: "trash")
                }
                .buttonStyle(QuietSecondaryButtonStyle())
            }
        }
    }

    private func healthBadge(_ health: LibraryHealthStatus) -> some View {
        let color: Color = {
            switch health {
            case .healthy: return .green
            case .volumeOffline: return .orange
            case .directoryMissing, .databaseMissing: return .red
            }
        }()
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(health.badgeTitle)
                .font(POTagsTheme.fontMicro)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
    }

    private var daemonStatusStrip: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(store.rpcConnected ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
            Text(store.rpcConnected ? "本地引擎已连接" : "本地引擎未连接")
                .font(POTagsTheme.fontBodyMedium)
                .help(store.daemonBridge.daemonDbPath ?? record.databaseFilePath)
            Spacer()
            Button(store.rpcConnected ? "重启引擎" : "立即连接") {
                Task {
                    let ok = await store.ensureBackendDaemonStarted(forDbDir: record.dbDir, forceRestart: true)
                    if ok {
                        await store.syncLocalLibraryToDaemon(rootPaths: roots.map(\.absPath))
                        await reloadRoots()
                        onShowToast("已重新连接本地引擎", false)
                    } else {
                        onShowToast(store.daemonBridge.lastDaemonError ?? "连接失败，请查看日志", true)
                    }
                }
            }
            .buttonStyle(QuietSecondaryButtonStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .quietSurfaceCard(cornerRadius: 12)
    }

    private func daemonErrorCard(_ error: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(POTagsTheme.iconRegular)
                .foregroundStyle(Color.red)
            Text(error)
                .font(POTagsTheme.fontFootnote)
                .foregroundStyle(Color.red)
                .lineLimit(3)
            Spacer()
            Button("查看日志") { showLogSheet = true }
                .buttonStyle(QuietSecondaryButtonStyle())
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.red.opacity(0.10)))
    }

    private func watchRootsSection(health: LibraryHealthStatus) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("原图文件夹")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .foregroundStyle(.secondary)
                Spacer()
                if isActiveLibrary && health.isHealthy && store.launchPhase == .workspace {
                    Button {
                        performRescan(rootId: nil)
                    } label: {
                        Label("全部增量扫描", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .disabled(rescanningRootId != nil || roots.isEmpty)

                    Button {
                        if let picked = POTagsFormatters.pickDirectory(title: "选择原图文件夹") {
                            isLinkingFolder = true
                            let folderName = URL(fileURLWithPath: picked).lastPathComponent
                            onShowToast("正在链接：\(folderName)", false)
                            Task {
                                let result = await store.mountNewReadOnlyDirectory(path: picked)
                                await reloadRoots()
                                isLinkingFolder = false
                                switch result {
                                case .success(let msg):
                                    onShowToast(msg, false)
                                case .failure(let err):
                                    onShowToast("链接失败：\(err.localizedDescription)", true)
                                }
                            }
                        }
                    } label: {
                        Label(isLinkingFolder ? "正在链接..." : "链接文件夹", systemImage: isLinkingFolder ? "hourglass" : "plus")
                    }
                    .buttonStyle(PrimaryActionButtonStyle())
                    .disabled(isLinkingFolder)
                }
            }

            if isLoadingRoots && roots.isEmpty {
                ProgressView()
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else if roots.isEmpty {
                POTagsEmptyStateView(
                    symbol: "folder.badge.questionmark",
                    title: health.isHealthy ? "尚未链接原图文件夹" : "暂时无法读取文件夹"
                )
                .frame(maxHeight: 220)
                .quietSurfaceCard(cornerRadius: 14)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(roots.enumerated()), id: \.element.id) { idx, root in
                            if idx > 0 { Divider().opacity(0.45) }
                            watchRootRow(root)
                        }
                    }
                    .quietSurfaceCard(cornerRadius: 14)
                }
            }
        }
    }

    private func watchRootRow(_ root: WatchRootInfo) -> some View {
        HStack(spacing: 12) {
            Circle()
                .fill(root.isOnline ? Color.green : Color.orange)
                .frame(width: 8, height: 8)
                .help(root.isOnline ? "目录在线" : "目录离线")

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(root.displayName)
                        .font(POTagsTheme.fontBodyMedium)
                        .lineLimit(1)
                    Text("\(root.assetCount) 项 · \(root.isOnline ? "在线" : "离线")")
                        .font(POTagsTheme.fontMicro)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Text(root.absPath)
                    .font(POTagsTheme.fontMicro)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(root.absPath)
            }

            Spacer(minLength: 6)

            Button {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: root.absPath)
            } label: {
                Image(systemName: "folder")
                    .font(POTagsTheme.iconSmall)
            }
            .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
            .disabled(!root.isOnline)
            .help("在访达中显示")

            if isActiveLibrary && health.isHealthy && store.launchPhase == .workspace {
                Button {
                    performRescan(rootId: root.rootId)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(POTagsTheme.iconSmall)
                }
                .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
                .disabled(!root.isOnline || rescanningRootId != nil)
                .help("立即增量扫描")

                Button {
                    pendingUnlinkRoot = root
                } label: {
                    Image(systemName: "trash")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(Color.red)
                }
                .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
                .help("移除链接（不删原图）")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }

    private func reloadRoots() async {
        isLoadingRoots = true
        let updated = await store.loadWatchRootsForManager(dbDir: record.dbDir)
        guard !Task.isCancelled else { return }
        roots = updated
        isLoadingRoots = false
    }

    private func performRescan(rootId: String?) {
        rescanningRootId = rootId ?? "__all__"
        Task {
            let outcome = await store.rescanActiveLibraryRoot(rootId: rootId)
            rescanningRootId = nil
            switch outcome {
            case .success(let msg):
                onShowToast(msg, false)
                await reloadRoots()
            case .failure(let err):
                onShowToast(err.localizedDescription, true)
            }
        }
    }

    private func performUnlink(root: WatchRootInfo) {
        Task {
            let outcome = await store.unlinkWatchRootFromActiveLibrary(root: root)
            switch outcome {
            case .success(let msg):
                onShowToast(msg, false)
                await reloadRoots()
            case .failure(let err):
                onShowToast(err.localizedDescription, true)
            }
        }
    }
}
