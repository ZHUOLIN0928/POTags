import SwiftUI
import POTagsCore

/// 网格密度调节弹窗：滑块采用草稿值 + 列数分桶与 110ms 节流提交，避免拖拽高频重建 LazyVGrid
struct GridDensityPopoverView: View {
    @Bindable var store: AppStore
    @Binding var isPresented: Bool
    var containerWidth: CGFloat = 1040

    @ViewState private var draftSize: Double = 152
    @ViewState private var isDraggingSlider: Bool = false
    @ViewState private var lastCommitAt: CFAbsoluteTime = 0
    @ViewState private var pendingCommitTask: Task<Void, Never>?

    private func targetColumnCount(for size: Double) -> Int {
        max(2, Int((max(240, containerWidth - 20) + 2) / (size + 2)))
    }

    private func snappedSize(forColumns cols: Int) -> Double {
        max(72, min(280, floor((max(240, containerWidth - 20) + 2) / Double(max(2, cols)) - 2)))
    }

    private func commitGridSize(_ value: Double) {
        let clamped = max(72, min(280, value))
        guard abs(store.gridItemSize - clamped) > 0.5 else { return }
        lastCommitAt = CFAbsoluteTimeGetCurrent()
        store.gridItemSize = clamped
    }

    private func scheduleDraftCommit(_ value: Double) {
        let currentCols = targetColumnCount(for: store.gridItemSize)
        let targetCols = targetColumnCount(for: value)
        guard targetCols != currentCols || abs(value - store.gridItemSize) >= 24 else { return }
        let elapsed = CFAbsoluteTimeGetCurrent() - lastCommitAt
        if elapsed >= 0.11 {
            pendingCommitTask?.cancel()
            pendingCommitTask = nil
            commitGridSize(snappedSize(forColumns: targetCols))
        } else {
            pendingCommitTask?.cancel()
            let waitMs = max(12, Int((0.11 - elapsed) * 1000))
            pendingCommitTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(waitMs))
                guard !Task.isCancelled else { return }
                let latestCols = targetColumnCount(for: draftSize)
                if latestCols != targetColumnCount(for: store.gridItemSize) {
                    commitGridSize(snappedSize(forColumns: latestCols))
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("网格大小")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(draftSize)) pt")
                    .font(POTagsTheme.fontMicro)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 6)
            .padding(.top, 2)

            HStack(spacing: 8) {
                Button {
                    let next = max(72, draftSize - 24)
                    draftSize = next
                    commitGridSize(next)
                } label: {
                    Image(systemName: "square.grid.3x3")
                        .font(POTagsTheme.iconSmall)
                }
                .buttonStyle(GhostIconButtonStyle(size: 26))
                .disabled(draftSize <= 72)
                .help("缩小 (⌘-)")

                Slider(
                    value: $draftSize,
                    in: 72...280,
                    onEditingChanged: { editing in
                        isDraggingSlider = editing
                        if !editing {
                            pendingCommitTask?.cancel()
                            pendingCommitTask = nil
                            commitGridSize(draftSize)
                        }
                    }
                )
                .controlSize(.small)
                .onChange(of: draftSize) { _, newValue in
                    guard isDraggingSlider else { return }
                    scheduleDraftCommit(newValue)
                }

                Button {
                    let next = min(280, draftSize + 24)
                    draftSize = next
                    commitGridSize(next)
                } label: {
                    Image(systemName: "square.grid.2x2")
                        .font(POTagsTheme.iconSmall)
                }
                .buttonStyle(GhostIconButtonStyle(size: 26))
                .disabled(draftSize >= 280)
                .help("放大 (⌘+)")
            }
            .padding(.horizontal, 4)

            Divider().opacity(0.4).padding(.vertical, 2)

            VStack(spacing: 2) {
                densityRow(title: "超紧凑", size: 92, isActive: draftSize <= 108)
                densityRow(title: "紧凑", size: 128, isActive: draftSize > 108 && draftSize <= 152)
                densityRow(title: "标准", size: 176, isActive: draftSize > 152 && draftSize < 216)
                densityRow(title: "大预览", size: 244, isActive: draftSize >= 216)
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
        .frame(width: 236)
        .onAppear { draftSize = store.gridItemSize }
        .onChange(of: store.gridItemSize) { _, newValue in
            if !isDraggingSlider && abs(draftSize - newValue) > 0.5 {
                draftSize = newValue
            }
        }
        .onDisappear {
            pendingCommitTask?.cancel()
            pendingCommitTask = nil
        }
    }

    private func densityRow(title: String, size: Double, isActive: Bool) -> some View {
        Button {
            draftSize = size
            commitGridSize(size)
            isPresented = false
        } label: {
            HStack {
                Text(title).font(POTagsTheme.fontBodyMedium)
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
