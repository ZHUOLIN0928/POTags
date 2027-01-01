import SwiftUI
import POTagsCore

/// 侧边栏左下角悬浮胶囊内的资源库切换按钮与快速切换浮层：
/// - 展示当前资源库图标、状态点与名称，点击弹出已知资源库清单，支持一键切库；
/// - 严禁在 Sidebar 内叠加玻璃修饰器，遵循纯正无玻璃胶囊交互。
public struct SidebarLibrarySwitcherRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore

    @ViewState private var showSwitcherPopover: Bool = false
    @ViewState private var isSwitching: Bool = false

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        let daemon = store.daemonBridge
        let hasError = daemon.lastDaemonError != nil
        let isHealthy = store.rpcConnected && !hasError
        let dotColor: Color = hasError ? .red : (isHealthy ? .green : .orange)

        Button {
            store.knownLibraries = store.libraryRegistry.loadRecords()
            showSwitcherPopover.toggle()
        } label: {
            HStack(spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: store.activeLibraryIconSymbol)
                        .font(POTagsTheme.iconRegular)
                        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                        .frame(width: 18, height: 18)

                    Circle()
                        .fill(dotColor)
                        .frame(width: 6.5, height: 6.5)
                        .overlay(
                            Circle()
                                .stroke(POTagsTheme.surface(for: colorScheme), lineWidth: 1.1)
                        )
                        .offset(x: 2, y: 2)
                }

                Text(store.activeLibraryName)
                    .font(POTagsTheme.fontFootnoteMedium)
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 2)

                Image(systemName: "chevron.up.chevron.down")
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 15, isSelected: showSwitcherPopover, fillWhenIdle: false))
        .help(hasError ? "后台服务异常 · 点击切换或管理资源库" : "快速切换资源库 (⌘⇧O)")
        .accessibilityLabel("当前资源库：\(store.activeLibraryName)")
        .popover(isPresented: $showSwitcherPopover, arrowEdge: .top) {
            quickSwitcherPopover
        }
    }

    private var quickSwitcherPopover: some View {
        let stdActive = POTagsDaemonPaths.standardizeDirectory(store.activeLibraryDbDir)
        let records = store.knownLibraries

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("切换资源库")
                    .font(POTagsTheme.fontBodyStrong)
                Spacer()
                if isSwitching {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if records.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(store.activeLibraryName)
                            .font(POTagsTheme.fontSubheadlineMedium)
                            .lineLimit(1)
                        Text(POTagsFormatters.shortPathDisplay(store.activeLibraryDbDir))
                            .font(POTagsTheme.fontMicro)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(records) { rec in
                            let isCurrent = POTagsDaemonPaths.standardizeDirectory(rec.dbDir) == stdActive
                            Button {
                                guard !isCurrent, !isSwitching else {
                                    showSwitcherPopover = false
                                    return
                                }
                                switchToLibrary(rec)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: rec.resolvedIconSymbol)
                                        .font(POTagsTheme.iconSmall)
                                        .foregroundStyle(isCurrent ? Color.accentColor : POTagsTheme.secondaryText(for: colorScheme))
                                        .frame(width: 16)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(rec.name)
                                            .font(POTagsTheme.fontSubheadlineMedium)
                                            .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                                            .lineLimit(1)
                                        Text(POTagsFormatters.shortPathDisplay(rec.dbDir))
                                            .font(POTagsTheme.fontMicro)
                                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer(minLength: 4)
                                    if isCurrent {
                                        Image(systemName: "checkmark")
                                            .font(POTagsTheme.iconMicro)
                                            .foregroundStyle(Color.accentColor)
                                    }
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, isSelected: isCurrent, fillWhenIdle: false))
                            .disabled(isSwitching)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }

            Divider().opacity(0.45)

            Button {
                showSwitcherPopover = false
                store.showLibraryManagerSheet = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus.square.on.square")
                        .font(POTagsTheme.iconSmall)
                    Text("管理或新建资源库…")
                        .font(POTagsTheme.fontFootnoteMedium)
                    Spacer()
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .buttonStyle(InlineTextButtonStyle(prominent: true))
        }
        .padding(14)
        .frame(width: 276)
    }

    private func switchToLibrary(_ record: KnownLibraryRecord) {
        isSwitching = true
        Task {
            let err = await store.openExistingLibrary(dbDir: record.dbDir, fallbackName: record.name)
            isSwitching = false
            showSwitcherPopover = false
            if let err {
                store.showToast("切换资源库失败：\(err)", isError: true)
            }
        }
    }
}
