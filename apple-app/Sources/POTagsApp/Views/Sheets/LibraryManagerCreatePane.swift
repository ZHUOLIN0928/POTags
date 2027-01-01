import SwiftUI
import POTagsCore

/// 资源库管理器右侧「新建资源库」表单（选名称 + 独立 DB 目录 + 初始只读链接的原图目录）
struct LibraryManagerCreatePane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore

    @Binding var name: String
    var reserveCloseButtonSpace: Bool = false
    let onCancel: () -> Void
    let onCreated: (String) -> Void

    @ViewState private var dbDir: String = ""
    @ViewState private var rootPaths: [String] = []
    @ViewState private var iconSymbol: String = KnownLibraryRecord.defaultIconSymbol
    @ViewState private var isCreating: Bool = false
    @ViewState private var errorMessage: String?
    @FocusState private var isNameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("新建资源库")
                    .font(POTagsTheme.fontTitle3)
                Spacer()
                Button("返回") { onCancel() }
                    .buttonStyle(QuietSecondaryButtonStyle())
            }
            .padding(.trailing, reserveCloseButtonSpace ? 36 : 0)

            if let errorMessage {
                InlineFeedbackBanner(message: errorMessage, isError: true) {
                    self.errorMessage = nil
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("图标与名称")
                            .font(POTagsTheme.fontCaptionSemibold)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            LibraryIconPickerButton(selectedSymbol: iconSymbol, size: 38) { iconSymbol = $0 }
                            TextField("例如：个人主库 / 旅拍精选", text: $name)
                                .textFieldStyle(.plain)
                                .font(POTagsTheme.fontBody)
                                .focused($isNameFocused)
                                .padding(11)
                                .potagsFieldChrome(isFocused: isNameFocused, cornerRadius: 10)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("存放位置")
                            .font(POTagsTheme.fontCaptionSemibold)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Text(dbDir.isEmpty ? "尚未选择目录" : dbDir)
                                .font(POTagsTheme.fontSubheadline)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("选择目录...") {
                                if let picked = POTagsFormatters.pickDirectory(
                                    title: "选择资源库存放位置",
                                    initialPath: dbDir.isEmpty ? POTagsFormatters.defaultLibraryDirectory() : dbDir
                                ) {
                                    dbDir = picked
                                }
                            }
                            .buttonStyle(QuietSecondaryButtonStyle())
                        }
                        .padding(12)
                        .quietSurfaceCard(cornerRadius: 12)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("原图文件夹")
                                .font(POTagsTheme.fontCaptionSemibold)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                if let picked = POTagsFormatters.pickDirectory(title: "选择原图文件夹") {
                                    let std = POTagsDaemonPaths.standardizeDirectory(picked)
                                    if !std.isEmpty && !rootPaths.contains(std) {
                                        rootPaths.append(std)
                                    }
                                }
                            } label: {
                                Label("添加文件夹", systemImage: "folder.badge.plus")
                            }
                            .buttonStyle(QuietSecondaryButtonStyle())
                        }

                        if rootPaths.isEmpty {
                            Text("未添加文件夹")
                                .font(POTagsTheme.fontFootnote)
                                .foregroundStyle(.secondary)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .quietSurfaceCard(cornerRadius: 12)
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(rootPaths.enumerated()), id: \.element) { idx, path in
                                    if idx > 0 { Divider().opacity(0.45) }
                                    HStack(spacing: 10) {
                                        Image(systemName: "folder")
                                            .font(POTagsTheme.iconSmall)
                                            .foregroundStyle(.secondary)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(URL(fileURLWithPath: path).lastPathComponent)
                                                .font(POTagsTheme.fontSubheadlineMedium)
                                            Text(path)
                                                .font(POTagsTheme.fontMicro)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                        Spacer()
                                        Button {
                                            rootPaths.removeAll { $0 == path }
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(POTagsTheme.iconMicro)
                                        }
                                        .buttonStyle(GhostIconButtonStyle(size: 24))
                                        .help("移除此初始目录")
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9)
                                }
                            }
                            .quietSurfaceCard(cornerRadius: 12)
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button("取消") { onCancel() }
                    .buttonStyle(QuietSecondaryButtonStyle())
                Button(isCreating ? "正在创建..." : "创建并打开资源库") {
                    submitCreate()
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .disabled(isCreating || dbDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .onAppear {
            if dbDir.isEmpty {
                dbDir = suggestedDefaultDbDir()
            }
        }
    }

    private func suggestedDefaultDbDir() -> String {
        let base = POTagsFormatters.defaultLibraryDirectory()
        let suffix = "Library-\(Int(Date().timeIntervalSince1970) % 10000)"
        return URL(fileURLWithPath: base, isDirectory: true).appendingPathComponent(suffix).path
    }

    private func submitCreate() {
        isCreating = true
        errorMessage = nil
        let targetName = name
        let targetDir = dbDir
        let targetRoots = rootPaths
        let targetIcon = iconSymbol
        Task {
            let err = await store.createAndOpenLibrary(name: targetName, dbDir: targetDir, rootPaths: targetRoots, iconSymbol: targetIcon)
            isCreating = false
            if let err {
                errorMessage = err
            } else {
                onCreated(POTagsDaemonPaths.standardizeDirectory(targetDir))
            }
        }
    }
}
