import SwiftUI
import POTagsCore

/// 网格密度调节弹窗：4 档离散预设（密集 / 紧凑 / 标准 / 宽松），杜绝连续拖拽卡顿
struct GridDensityPopoverView: View {
    @Bindable var store: AppStore
    @Binding var isPresented: Bool
    var containerWidth: CGFloat = 1040

    private var activePreset: GridDensityPreset {
        GridDensityPreset.nearest(for: store.gridItemSize)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("网格大小")
                .font(POTagsTheme.fontCaptionSemibold)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.top, 2)

            VStack(spacing: 2) {
                ForEach(GridDensityPreset.allCases) { preset in
                    densityRow(preset: preset, isActive: activePreset == preset)
                }
            }

            Divider().opacity(0.4).padding(.vertical, 2)

            Toggle("按月份分组", isOn: Binding(
                get: { store.preferences.groupByMonth },
                set: { store.preferences.groupByMonth = $0 }
            ))
            .toggleStyle(.switch)
            .font(POTagsTheme.fontFootnoteMedium)
            .padding(.horizontal, 6)
        }
        .padding(14)
        .frame(width: 210)
    }

    private func densityRow(preset: GridDensityPreset, isActive: Bool) -> some View {
        Button {
            if abs(store.gridItemSize - preset.itemSize) > 0.5 {
                store.gridItemSize = preset.itemSize
            }
            isPresented = false
        } label: {
            HStack {
                Text(preset.title).font(POTagsTheme.fontBodyMedium)
                Spacer()
                if isActive {
                    Image(systemName: "checkmark")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, isSelected: isActive, fillWhenIdle: false))
    }
}

/// 照片墙多维筛选弹窗（固定标题行高度零抖动）
struct GridFilterPopoverView: View {
    @Bindable var store: AppStore

    private var ocrJob: BackgroundJob? {
        store.jobsState.status.jobs.first(where: { $0.jobId == "job-ocr" })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                Text("筛选")
                    .font(POTagsTheme.fontBodyStrong)
                Spacer()
                Button("重置") {
                    store.gridFilter.reset()
                    store.triggerAssetsRefresh()
                }
                .buttonStyle(InlineTextButtonStyle())
                .opacity(store.gridFilter.isActive ? 1 : 0)
                .disabled(!store.gridFilter.isActive)
            }
            .frame(height: 26)

            HStack {
                Text("类型")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .foregroundStyle(.secondary)
                Spacer()
                LiquidGlassMenuPicker(
                    selection: $store.gridFilter.mediaType,
                    options: GridMediaTypeFilter.allCases.map { LiquidGlassMenuOption(title: $0.rawValue, value: $0) }
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("来源")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .foregroundStyle(.secondary)
                LiquidGlassSegmentedControl(
                    options: Array(QuickFilterKind.allCases),
                    selected: store.gridFilter.source,
                    height: 28,
                    horizontalPadding: 8,
                    fullWidth: true,
                    label: { $0.rawValue },
                    onSelect: { store.gridFilter.source = $0 }
                )
            }

            Divider().opacity(0.45)

            VStack(spacing: 10) {
                Toggle("仅看收藏", isOn: $store.gridFilter.favoritesOnly)
                    .toggleStyle(.switch)
                Toggle("仅看含文字", isOn: $store.gridFilter.hasTextOnly)
                    .toggleStyle(.switch)
            }

            if store.gridFilter.hasTextOnly, let job = ocrJob, job.status != .completed {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("文字识别进行中（\(job.processedItems)/\(job.totalItems)）")
                        .font(POTagsTheme.fontMicro)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .frame(width: 268)
        .onChange(of: store.gridFilter) { _, _ in
            store.triggerAssetsRefresh()
        }
    }
}
