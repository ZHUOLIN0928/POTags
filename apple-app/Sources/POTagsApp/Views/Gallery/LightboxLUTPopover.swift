import SwiftUI
import POTagsCore

/// 大图顶部「全局 LUT 还原模式」弹窗：
/// - 预分组 + 按需折叠 + LazyVStack 渲染，首次打开仅展开当前匹配设备，彻底消除点击卡顿；
/// - 内置实时搜索，支持按设备名称或 LUT 文件名秒筛。
struct LightboxLUTPopover: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openSettings) private var openSettings
    @Bindable var store: AppStore

    let profile: DetectedMediaColorProfile?
    let activeLUT: DiscoveredLUTItem?
    let isLUTActive: Bool
    let onSelectLUT: (DiscoveredLUTItem?) -> Void

    @ViewState private var searchQuery: String = ""
    @ViewState private var expandedGroupIds: Set<String> = []
    @ViewState private var hasInitializedExpanded: Bool = false

    private var trimmedQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var filteredGroups: [LUTDeviceGroup] {
        let base = orderedGroups
        let q = trimmedQuery
        guard !q.isEmpty else { return base }
        return base.compactMap { group in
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

    private var orderedGroups: [LUTDeviceGroup] {
        let all = store.lutState.groupedLUTs
        guard let devKey = profile?.detectedDeviceKey else { return all }
        return all.sorted { lhs, rhs in
            if lhs.id == devKey && rhs.id != devKey { return true }
            if rhs.id == devKey && lhs.id != devKey { return false }
            return false
        }
    }

    var body: some View {
        @Bindable var prefs = store.preferences
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动 LUT 色彩还原")
                        .font(POTagsTheme.fontBodyStrong)
                    Text(detectionSubtitle)
                        .font(POTagsTheme.fontMicro)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                Toggle("", isOn: $prefs.enableAutoLUTRestore)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }

            if !store.lutState.discoveredLUTs.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(.secondary)
                    TextField("搜索设备或 LUT 名称...", text: $searchQuery)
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

            Divider().opacity(0.4)

            if store.lutState.discoveredLUTs.isEmpty {
                Text("本机尚未发现 .cube 还原 LUT，可在「设置 → 色彩与 LUT」导入或从 GitHub 下载。")
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        Button {
                            onSelectLUT(nil)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: !isLUTActive ? "checkmark" : "circle.slash")
                                    .font(POTagsTheme.iconSmall)
                                    .frame(width: 16)
                                Text("原片色彩（不应用 LUT）")
                                    .font(POTagsTheme.fontSubheadline)
                                Spacer()
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                        }
                        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, isSelected: !isLUTActive, fillWhenIdle: false))

                        if let recent = store.lutState.lastUsedManualLUT, recent.id != activeLUT?.id || !isLUTActive {
                            Button {
                                onSelectLUT(recent)
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(POTagsTheme.iconSmall)
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 16)
                                    Text("最近使用：\(recent.name)")
                                        .font(POTagsTheme.fontSubheadline)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                            }
                            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, isSelected: false, fillWhenIdle: false))
                        }

                        if filteredGroups.isEmpty {
                            Text("未找到匹配的设备或 LUT")
                                .font(POTagsTheme.fontCaption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 14)
                        } else {
                            ForEach(filteredGroups) { group in
                                deviceGroupSection(group)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(maxHeight: 280)
            }

            Divider().opacity(0.4)

            HStack {
                Text("共 \(store.lutState.groupedLUTs.count) 类设备 · \(store.lutState.discoveredLUTs.count) 个 LUT")
                    .font(POTagsTheme.fontMicro)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("管理与下载...") {
                    openSettings()
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(InlineTextButtonStyle())
            }
        }
        .padding(14)
        .frame(width: 336)
        .onAppear {
            guard !hasInitializedExpanded else { return }
            hasInitializedExpanded = true
            if let activeGroup = activeLUT?.devicePackId {
                expandedGroupIds.insert(activeGroup)
            } else if let devKey = profile?.detectedDeviceKey,
                      store.lutState.groupedLUTs.contains(where: { $0.id == devKey }) {
                expandedGroupIds.insert(devKey)
            } else if let first = orderedGroups.first {
                expandedGroupIds.insert(first.id)
            }
        }
    }

    private func deviceGroupSection(_ group: LUTDeviceGroup) -> some View {
        let isExpanded = !trimmedQuery.isEmpty || expandedGroupIds.contains(group.id)
        let isMatchedDevice = group.id == profile?.detectedDeviceKey
        return VStack(alignment: .leading, spacing: 3) {
            Button {
                if expandedGroupIds.contains(group.id) {
                    expandedGroupIds.remove(group.id)
                } else {
                    expandedGroupIds.insert(group.id)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(POTagsTheme.iconMicro)
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text(group.title)
                        .font(POTagsTheme.fontCaptionSemibold)
                        .lineLimit(1)
                    if isMatchedDevice {
                        Text("匹配当前设备")
                            .font(POTagsTheme.fontMicro)
                            .foregroundStyle(Color.accentColor)
                    }
                    Spacer()
                    Text("\(group.items.count)")
                        .font(POTagsTheme.fontMicro)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 7, fillWhenIdle: false))

            if isExpanded {
                ForEach(group.items) { item in
                    let selected = activeLUT?.id == item.id && isLUTActive
                    Button {
                        onSelectLUT(item)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: selected ? "checkmark" : "camera.filters")
                                .font(POTagsTheme.iconSmall)
                                .foregroundStyle(selected ? Color.accentColor : .secondary)
                                .frame(width: 16)
                            Text(item.name)
                                .font(POTagsTheme.fontSubheadline)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                        }
                        .padding(.leading, 22)
                        .padding(.trailing, 10)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(SubtleCardButtonStyle(cornerRadius: 7, isSelected: selected, fillWhenIdle: false))
                }
            }
        }
    }

    private var detectionSubtitle: String {
        guard let profile else { return "正在检测拍摄设备与色彩空间..." }
        if profile.isLogFootage {
            let reason = profile.logConfidenceReason ?? "检测到 Log 灰片"
            return "\(profile.displayDeviceLabel) · \(reason)"
        }
        let csLabel = profile.colorSpaceSummary ?? "标准 Rec.709"
        return "\(profile.displayDeviceLabel) · \(csLabel)（原片色彩）"
    }
}
