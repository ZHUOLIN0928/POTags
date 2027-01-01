import SwiftUI
import AppKit
import POTagsCore

struct LibraryManagerSidebarRow: View {
    let record: KnownLibraryRecord
    let isSelected: Bool
    let isActive: Bool
    let status: LibraryHealthStatus?
    let onSelect: () -> Void
    let onClearIndex: () -> Void
    let onRemove: () -> Void

    private var dotColor: Color {
        switch status {
        case nil: return .secondary
        case .healthy: return .green
        case .volumeOffline: return .orange
        case .directoryMissing, .databaseMissing: return .red
        }
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 9) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: record.resolvedIconSymbol)
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(isActive ? Color.accentColor : .secondary)
                        .frame(width: 18, height: 18)
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                        .offset(x: 2, y: 2)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(record.name)
                            .font(POTagsTheme.fontSubheadlineMedium)
                            .lineLimit(1)
                        if isActive {
                            Text("当前")
                                .font(POTagsTheme.fontMicro)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(status?.isHealthy == false ? (status?.badgeTitle ?? "") : POTagsFormatters.shortPathDisplay(record.dbDir))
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
        .contextMenu {
            Button("一键清空资源库索引", role: .destructive, action: onClearIndex)
            Button("在访达中显示") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: record.dbDir)
            }
            Divider()
            Button("从列表移除", role: .destructive, action: onRemove)
        }
        .help(record.dbDir)
        .accessibilityValue(status?.badgeTitle ?? "正在检查")
    }
}

struct LibraryManagerDraftSidebarRow: View {
    let draftName: String

    var body: some View {
        let displayName = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        HStack(spacing: 9) {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(displayName.isEmpty ? "新建资源库" : displayName)
                        .font(POTagsTheme.fontSubheadlineMedium)
                        .lineLimit(1)
                    Text("新建")
                        .font(POTagsTheme.fontMicro)
                        .foregroundStyle(Color.accentColor)
                }
                Text("正在配置")
                    .font(POTagsTheme.fontFootnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(0.12))
        )
    }
}

/// 设置页内嵌的多资源库切换与快速新建区块
struct SettingsLibrariesSection: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    let onLibraryActivated: (String) -> Void
    let onFeedback: (String, Bool) -> Void

    @ViewState private var isSwitching: Bool = false
    @ViewState private var isCreating: Bool = false
    @ViewState private var showCreateForm: Bool = false
    @ViewState private var newName: String = "我的资源库"
    @ViewState private var newDbDir: String = ""
    @ViewState private var newIconSymbol: String = KnownLibraryRecord.defaultIconSymbol
    @ViewState private var pendingRemove: KnownLibraryRecord?
    @FocusState private var isNewNameFocused: Bool

    var body: some View {
        let stdActive = POTagsDaemonPaths.standardizeDirectory(store.activeLibraryDbDir)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("全部资源库")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 4)
                Spacer()
                Button("打开已有…") { pickAndOpenExisting() }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .disabled(isSwitching || isCreating)
                Button {
                    withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                        showCreateForm.toggle()
                        if showCreateForm {
                            newName = "我的资源库"
                            newDbDir = suggestedDbDir()
                            isNewNameFocused = true
                        }
                    }
                } label: {
                    Label(showCreateForm ? "收起" : "新建资源库", systemImage: showCreateForm ? "chevron.up" : "plus")
                }
                .buttonStyle(QuietSecondaryButtonStyle())
            }

            if showCreateForm { createCard }

            VStack(spacing: 0) {
                if store.knownLibraries.isEmpty {
                    libraryRow(name: store.activeLibraryName, dbDir: store.activeLibraryDbDir, isCurrent: true, record: nil)
                } else {
                    ForEach(Array(store.knownLibraries.enumerated()), id: \.element.id) { idx, rec in
                        if idx > 0 { SettingsRowDivider() }
                        let isCurrent = POTagsDaemonPaths.standardizeDirectory(rec.dbDir) == stdActive
                        libraryRow(name: rec.name, dbDir: rec.dbDir, isCurrent: isCurrent, record: rec)
                    }
                }
            }
            .quietSurfaceCard(cornerRadius: 14)
        }
        .confirmationDialog(
            "从列表移除「\(pendingRemove?.name ?? "")」？",
            isPresented: Binding(get: { pendingRemove != nil }, set: { if !$0 { pendingRemove = nil } }),
            titleVisibility: .visible
        ) {
            Button("从列表移除", role: .destructive) {
                if let rec = pendingRemove {
                    store.removeLibraryFromRegistry(dbDir: rec.dbDir)
                    onFeedback("已从列表移除「\(rec.name)」", false)
                }
                pendingRemove = nil
            }
            Button("取消", role: .cancel) { pendingRemove = nil }
        } message: {
            Text("仅从快捷列表移除记录，不会删除磁盘上的文件。")
        }
    }

    private var createCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Text("图标与名称").font(POTagsTheme.fontBody)
                Spacer()
                LibraryIconPickerButton(selectedSymbol: newIconSymbol, size: 32) { newIconSymbol = $0 }
                TextField("例如：个人主库", text: $newName)
                    .textFieldStyle(.plain)
                    .font(POTagsTheme.fontBody)
                    .multilineTextAlignment(.trailing)
                    .focused($isNewNameFocused)
                    .frame(width: 220)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .potagsFieldChrome(isFocused: isNewNameFocused, cornerRadius: 8)
            }
            HStack(spacing: 10) {
                Text("存放位置").font(POTagsTheme.fontBody)
                Spacer()
                Text(POTagsFormatters.shortPathDisplay(newDbDir))
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Button("选择…") {
                    if let picked = POTagsFormatters.pickDirectory(
                        title: "选择新资源库存放位置",
                        initialPath: newDbDir.isEmpty ? POTagsFormatters.defaultLibraryDirectory() : newDbDir
                    ) {
                        newDbDir = picked
                    }
                }
                .buttonStyle(QuietSecondaryButtonStyle())
            }
            HStack {
                Spacer()
                Button("取消") { showCreateForm = false }.buttonStyle(QuietSecondaryButtonStyle())
                Button(isCreating ? "正在创建…" : "创建并打开") { submitCreate() }
                    .buttonStyle(PrimaryActionButtonStyle())
                    .disabled(isCreating || newDbDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(16)
        .quietSurfaceCard(cornerRadius: 14)
    }

    private func libraryRow(name: String, dbDir: String, isCurrent: Bool, record: KnownLibraryRecord?) -> some View {
        let health = LibraryDirectoryInspector.evaluateHealth(forDbDir: dbDir)
        let dotColor: Color = {
            switch health {
            case .healthy: return .green
            case .volumeOffline: return .orange
            case .directoryMissing, .databaseMissing: return .red
            }
        }()
        return HStack(spacing: 10) {
            LibraryIconPickerButton(
                selectedSymbol: record?.resolvedIconSymbol ?? store.activeLibraryIconSymbol,
                size: 32
            ) { symbol in
                store.updateLibraryIcon(dbDir: dbDir, iconSymbol: symbol)
            }
            Circle().fill(dotColor).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(POTagsTheme.fontBodyMedium).lineLimit(1)
                Text(health.isHealthy ? POTagsFormatters.shortPathDisplay(dbDir) : health.badgeTitle)
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(health.isHealthy ? Color.secondary : Color.red)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if isCurrent {
                Text("当前使用")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
            } else if let record {
                Button("切换") { switchTo(record) }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .disabled(isSwitching || !health.isHealthy)
            }
            Button {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dbDir)
            } label: {
                Image(systemName: "folder").font(POTagsTheme.iconSmall)
            }
            .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
            .help("在访达中显示")

            if !isCurrent, let record {
                Button {
                    pendingRemove = record
                } label: {
                    Image(systemName: "trash").font(POTagsTheme.iconSmall).foregroundStyle(Color.red)
                }
                .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
                .help("从列表移除")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .help(dbDir)
    }

    private func suggestedDbDir() -> String {
        let base = POTagsFormatters.defaultLibraryDirectory()
        let suffix = "Library-\(Int(Date().timeIntervalSince1970) % 10000)"
        return URL(fileURLWithPath: base, isDirectory: true).appendingPathComponent(suffix).path
    }

    private func submitCreate() {
        isCreating = true
        let targetName = newName
        let targetDir = newDbDir
        let targetIcon = newIconSymbol
        Task {
            let err = await store.createAndOpenLibrary(name: targetName, dbDir: targetDir, rootPaths: [], iconSymbol: targetIcon)
            isCreating = false
            if let err {
                onFeedback("创建资源库失败：\(err)", true)
            } else {
                showCreateForm = false
                onLibraryActivated(store.activeLibraryName)
                onFeedback("已创建并切换到「\(store.activeLibraryName)」", false)
            }
        }
    }

    private func switchTo(_ record: KnownLibraryRecord) {
        isSwitching = true
        Task {
            let err = await store.openExistingLibrary(dbDir: record.dbDir, fallbackName: record.name)
            isSwitching = false
            if let err {
                onFeedback("切换资源库失败：\(err)", true)
            } else {
                onLibraryActivated(store.activeLibraryName)
                onFeedback("已切换到「\(store.activeLibraryName)」", false)
            }
        }
    }

    private func pickAndOpenExisting() {
        guard let picked = POTagsFormatters.pickDirectory(
            title: "选择已有资源库目录",
            initialPath: POTagsFormatters.defaultLibraryDirectory()
        ) else { return }
        isSwitching = true
        Task {
            let err = await store.openExistingLibrary(dbDir: picked)
            isSwitching = false
            if let err {
                onFeedback("无法打开所选目录：\(err)", true)
            } else {
                onLibraryActivated(store.activeLibraryName)
                onFeedback("已打开「\(store.activeLibraryName)」", false)
            }
        }
    }
}
