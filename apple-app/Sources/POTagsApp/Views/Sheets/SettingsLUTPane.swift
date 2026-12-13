import SwiftUI
import AppKit
import POTagsCore

/// 设置 -> 色彩与 LUT 分栏（全局还原开关、按设备分组与实时搜索本机 LUT、各品牌设备按需下载）
struct SettingsLUTPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore

    @ViewState private var searchQuery: String = ""
    @ViewState private var expandedGroupIds: Set<String> = []
    @ViewState private var feedbackMessage: String?
    @ViewState private var feedbackIsError: Bool = false

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var filteredGroups: [LUTDeviceGroup] {
        let groups = store.lutState.groupedLUTs
        let q = trimmedQuery
        guard !q.isEmpty else { return groups }
        return groups.compactMap { group in
            if group.title.lowercased().contains(q) || group.subtitle.lowercased().contains(q) {
                return group
            }
            let matched = group.items.filter {
                $0.name.lowercased().contains(q) || $0.sourceLabel.lowercased().contains(q)
            }
            guard !matched.isEmpty else { return nil }
            return LUTDeviceGroup(id: group.id, title: group.title, subtitle: group.subtitle, items: matched)
        }
    }

    var body: some View {
        @Bindable var prefs = store.preferences
        let lutState = store.lutState

        VStack(alignment: .leading, spacing: 18) {
            if let feedbackMessage {
                InlineFeedbackBanner(message: feedbackMessage, isError: feedbackIsError) {
                    self.feedbackMessage = nil
                }
            }

            SettingsGroupCard("自动色彩还原") {
                SettingsToggleRow(
                    title: "根据拍摄设备自动还原 Log 画面（LUT）",
                    infoHint: "打开 DJI D-Log/D-Log M、Apple Log、Sony S-Log3 等灰片照片或视频时，实时在 GPU 上非破坏性还原 Rec.709 色彩；普通 Rec.709 自动跳过。",
                    isOn: $prefs.enableAutoLUTRestore
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "检测到未知设备时自动从 GitHub 拉取 LUT",
                    infoHint: "若本机尚未安装当前拍摄设备的还原 LUT，将自动从 GitHub 检索公开 3D .cube 校验并缓存至外置盘。",
                    isOn: $prefs.autoFetchUnknownDeviceLUT
                )
            }

            SettingsGroupCard("本机与外置盘已就绪 LUT（\(lutState.groupedLUTs.count) 类设备 · \(lutState.discoveredLUTs.count) 个）") {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            Task {
                                await store.refreshLocalLUTInventory()
                                feedbackIsError = false
                                feedbackMessage = "扫描完成，共发现 \(store.lutState.discoveredLUTs.count) 个本地 .cube LUT"
                            }
                        } label: {
                            Label(lutState.isScanningLocal ? "正在扫描..." : "重新扫描", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        .disabled(lutState.isScanningLocal)

                        Button {
                            if let picked = POTagsFormatters.pickDirectory(title: "选择包含 .cube LUT 的文件夹") {
                                Task {
                                    let (ok, msg) = await store.importLocalLUT(fromPath: picked)
                                    feedbackIsError = !ok
                                    feedbackMessage = msg
                                }
                            }
                        } label: {
                            Label("导入目录", systemImage: "folder.badge.plus")
                        }
                        .buttonStyle(QuietSecondaryButtonStyle())

                        Button {
                            if let picked = POTagsFormatters.pickFile(title: "选择 .cube LUT 文件") {
                                Task {
                                    let (ok, msg) = await store.importLocalLUT(fromPath: picked)
                                    feedbackIsError = !ok
                                    feedbackMessage = msg
                                }
                            }
                        } label: {
                            Label("导入 .cube", systemImage: "doc.badge.plus")
                        }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        Spacer()
                    }

                    if !lutState.discoveredLUTs.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(POTagsTheme.iconSmall)
                                .foregroundStyle(.secondary)
                            TextField("搜索设备品牌或 LUT 名称...", text: $searchQuery)
                                .textFieldStyle(.plain)
                                .font(POTagsTheme.fontSubheadline)
                            if !searchQuery.isEmpty {
                                Button {
                                    searchQuery = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(POTagsTheme.iconSmall)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(GhostIconButtonStyle(size: 20))
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(POTagsTheme.elevatedSurface(for: colorScheme))
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if !filteredGroups.isEmpty {
                    SettingsRowDivider()
                    LazyVStack(spacing: 0) {
                        ForEach(Array(filteredGroups.enumerated()), id: \.element.id) { gIdx, group in
                            if gIdx > 0 { SettingsRowDivider() }
                            settingsLUTGroupView(group)
                        }
                    }
                }
            }

            SettingsGroupCard("按拍摄设备下载官方/开源还原 LUT") {
                ForEach(Array(LUTCatalogManager.builtInDevicePacks.enumerated()), id: \.element.id) { idx, pack in
                    if idx > 0 { SettingsRowDivider() }
                    devicePackRow(pack)
                }
            }
        }
        .task {
            if store.lutState.discoveredLUTs.isEmpty {
                await store.refreshLocalLUTInventory()
            }
        }
    }

    private func settingsLUTGroupView(_ group: LUTDeviceGroup) -> some View {
        let isExpanded = !trimmedQuery.isEmpty || expandedGroupIds.contains(group.id)
        return VStack(spacing: 0) {
            Button {
                if expandedGroupIds.contains(group.id) {
                    expandedGroupIds.remove(group.id)
                } else {
                    expandedGroupIds.insert(group.id)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(POTagsTheme.iconMicro)
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text(group.title)
                        .font(POTagsTheme.fontBodyMedium)
                    Text(group.subtitle)
                        .font(POTagsTheme.fontMicro)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(group.items.count) 个")
                        .font(POTagsTheme.fontMicro)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 0, fillWhenIdle: false))

            if isExpanded {
                ForEach(group.items) { item in
                    HStack(spacing: 10) {
                        Image(systemName: "camera.filters")
                            .font(POTagsTheme.iconSmall)
                            .foregroundStyle(.secondary)
                        Text(item.name)
                            .font(POTagsTheme.fontSubheadline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: item.filePath)])
                        } label: {
                            Image(systemName: "folder")
                                .font(POTagsTheme.iconSmall)
                        }
                        .buttonStyle(GhostIconButtonStyle(size: 26, filledBackground: true))
                        .help("在访达中显示：\(item.filePath)")
                    }
                    .padding(.leading, 36)
                    .padding(.trailing, 16)
                    .padding(.vertical, 6)
                }
            }
        }
    }

    private func devicePackRow(_ pack: LUTDevicePack) -> some View {
        let matched = store.lutState.luts(forPackId: pack.id)
        let isDownloading = store.lutState.downloadingPackIds.contains(pack.id)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(pack.title)
                        .font(POTagsTheme.fontBodyMedium)
                    if !matched.isEmpty {
                        Text("已就绪 · \(matched.count)")
                            .font(POTagsTheme.fontMicro)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
                    }
                }
                Text(pack.logProfile)
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if isDownloading {
                ProgressView()
                    .controlSize(.small)
                    .padding(.trailing, 8)
            } else {
                Button(matched.isEmpty ? "从 GitHub 下载" : "更新/补充") {
                    Task {
                        let (ok, msg) = await store.downloadLUTPackFromGitHub(pack)
                        feedbackIsError = !ok
                        feedbackMessage = msg
                    }
                }
                .buttonStyle(QuietSecondaryButtonStyle())
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}
