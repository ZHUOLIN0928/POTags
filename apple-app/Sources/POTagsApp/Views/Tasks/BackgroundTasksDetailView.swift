import SwiftUI
import POTagsCore

public enum TaskStatusFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case active = "队列"
    case attention = "需重试"
    case completed = "已完成"

    public var id: String { rawValue }
}

/// 后台活动完整详情视图：
/// - 顶栏采用真正的 `ProgressiveTopEdgeBlur` 渐进模糊底衬，滚动进度条绝不穿透文字；
/// - 启用浮动 `.overlay` 滚动条（零右侧白槽）；同心圆角卡片与大气按钮比例。
public struct BackgroundTasksDetailView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let leadingSafeInset: CGFloat

    @ViewState private var statusFilter: TaskStatusFilter = .all
    @ViewState private var showCompletedSection: Bool = false
    @ViewState private var confirmLibraryRerun = false
    @ViewState private var libraryRerunScope: AppStore.JobScope?

    public init(store: AppStore, leadingSafeInset: CGFloat = 0) {
        self.store = store
        self.leadingSafeInset = leadingSafeInset
    }

    private var activeJobs: [BackgroundJob] {
        store.jobsState.status.jobs.filter { !$0.isFinishedSuccessfully }.sorted { $0.precedesInQueue($1) }
    }

    private var completedJobs: [BackgroundJob] {
        store.jobsState.status.jobs.filter { $0.isFinishedSuccessfully }
    }

    private var filteredJobs: [BackgroundJob] {
        switch statusFilter {
        case .all:
            return activeJobs + completedJobs
        case .active:
            return activeJobs.filter { !$0.isTerminalFailure }
        case .attention:
            return activeJobs.filter { $0.isTerminalFailure }
        case .completed:
            return completedJobs
        }
    }

    public var body: some View {
        let status = store.jobsState.status
        ZStack(alignment: .top) {
            POTagsTheme.canvas(for: colorScheme)
                .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) {
                            statusFilterBar
                            Spacer()
                            semanticReanalyzeMenu
                            policyPicker
                        }
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                statusFilterBar
                                Spacer()
                                semanticReanalyzeMenu
                            }
                            policyPicker
                        }
                    }

                    if store.jobsState.statusUnavailable {
                        HStack {
                            Label("暂时无法更新全部任务状态", systemImage: "exclamationmark.triangle")
                            Spacer()
                            Button("重新加载") { Task { await store.refreshJobs() } }
                                .buttonStyle(InlineTextButtonStyle(prominent: true))
                                .keyboardShortcut("r", modifiers: .command)
                        }
                        .font(POTagsTheme.fontFootnote)
                    } else if store.videoCount > 0, store.dataSourceMode != .goldenFixtures,
                              !status.jobs.contains(where: { $0.jobType == "video_timeline" }) {
                        Label("引擎未单独报告视频时间轴进度", systemImage: "info.circle")
                            .font(POTagsTheme.fontFootnote)
                            .foregroundStyle(.secondary)
                    }

                    if let budget = status.resourceBudget {
                        DisclosureGroup {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), alignment: .leading)], spacing: 14) {
                                budgetMetric(title: "引擎内存", value: "\(budget.memoryFootprintMb) MB")
                                if let cpu = budget.cpuUsagePct {
                                    budgetMetric(title: "系统 CPU", value: "\(Int(cpu.rounded()))%")
                                }
                                if let avail = budget.availableMemoryPct {
                                    budgetMetric(title: "可用内存", value: "\(Int(avail.rounded()))%")
                                }
                                budgetMetric(title: "供电状态", value: budget.onAcPower ? "外接电源" : "电池节能")
                                budgetMetric(
                                    title: "调度状态",
                                    value: status.globalPolicy == .auto
                                        ? (budget.autoTierLabel ?? "智能均衡")
                                        : status.globalPolicy.shortLabel
                                )
                            }
                            .padding(.top, 12)
                        } label: {
                            Label("资源使用", systemImage: "memorychip")
                                .font(POTagsTheme.fontBodyMedium)
                        }
                        .padding(16)
                        .quietSurfaceCard(cornerRadius: 16)
                    }

                    if filteredJobs.isEmpty {
                        POTagsEmptyStateView(
                            symbol: "checkmark.circle",
                            title: "当前筛选下暂无任务"
                        )
                        .frame(minHeight: 220)
                    } else if statusFilter == .all {
                        VStack(spacing: 12) {
                            ForEach(activeJobs) { job in
                                jobRow(job)
                            }
                            if !completedJobs.isEmpty {
                                completedCollapsibleSection
                            }
                        }
                    } else {
                        VStack(spacing: 12) {
                            ForEach(filteredJobs) { job in
                                jobRow(job)
                            }
                        }
                    }

                    if !store.jobsState.logs.isEmpty {
                        DisclosureGroup("近期活动") { logsSection }
                            .font(POTagsTheme.fontBodyMedium)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 84)
                .padding(.bottom, 32)
            }
            .nativeSoftTopEdgeBlur()
            .forceOverlayScrollbars()

            // True Progressive Top Edge Blur + Drag Guard + Floating Header
            ZStack(alignment: .top) {
                ProgressiveTopEdgeBlur(height: 92)
                TopBarWindowDragGuard().frame(height: 68)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("后台活动")
                            .font(POTagsTheme.fontTitle2)
                            .tracking(-0.4)
                        Text(store.jobsState.statusUnavailable ? "状态未更新" : status.activeSummary)
                            .font(POTagsTheme.fontFootnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        store.returnFromBackgroundTasks()
                    } label: {
                        Text("返回上一视图")
                            .font(POTagsTheme.fontBodyMedium)
                            .padding(.horizontal, 16)
                    }
                    .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                    .keyboardShortcut("[", modifiers: .command)
                }
                .padding(.leading, 24 + leadingSafeInset)
                .padding(.trailing, 24)
                .padding(.top, 14)
            }
        }
    }

    private var policyPicker: some View {
        PolicySegmentedControl(selected: store.jobsState.status.globalPolicy) { policy in
            Task { await store.setJobPolicy(policy) }
        }
        .frame(width: 312)
    }

    private var semanticReanalyzeMenu: some View {
        Menu {
            Button {
                Task { await store.reanalyzeSemanticIndex(forceAll: false) }
            } label: {
                Label("仅补做缺失与失败项", systemImage: "arrow.triangle.2.circlepath")
            }
            Button {
                libraryRerunScope = store.jobScope
                confirmLibraryRerun = true
            } label: {
                Label("重新识别全库", systemImage: "sparkles")
            }
        } label: {
            Label("重新语义识别", systemImage: "sparkles")
                .font(POTagsTheme.fontFootnoteMedium)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            Capsule(style: .continuous)
                .fill(POTagsTheme.elevatedSurface(for: colorScheme))
        )
        .help("手动补跑缺失项，或清空旧向量后重新识别全库")
        .disabled(store.jobsState.statusUnavailable || store.dataSourceMode == .goldenFixtures
                  || store.jobsState.status.globalPolicy == .paused)
        .confirmationDialog("重新识别整个图库？", isPresented: $confirmLibraryRerun) {
            Button("重新识别全库", role: .destructive) {
                let scope = libraryRerunScope
                Task {
                    guard scope == store.jobScope else { return }
                    await store.reanalyzeSemanticIndex(forceAll: true)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("已有语义向量将被清空并重建，不会修改原片。")
        }
    }

    private var statusFilterBar: some View {
        LiquidGlassSegmentedControl(
            options: Array(TaskStatusFilter.allCases),
            selected: statusFilter,
            height: 30,
            horizontalPadding: 14,
            label: { $0.rawValue },
            onSelect: { statusFilter = $0 }
        )
    }

    private func budgetMetric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(POTagsTheme.fontCaption)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            Text(value)
                .font(POTagsTheme.fontBodyStrong)
                .monospacedDigit()
        }
    }

    private var completedCollapsibleSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    showCompletedSection.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(POTagsTheme.iconRegular)
                        .foregroundStyle(Color.green)
                    Text("已完成任务 (\(completedJobs.count))")
                        .font(POTagsTheme.fontBodyMedium)
                        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(POTagsTheme.iconMicro)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        .rotationEffect(.degrees(showCompletedSection ? 90 : 0))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 14, isSelected: showCompletedSection, fillWhenIdle: true))

            if showCompletedSection {
                VStack(spacing: 10) {
                    ForEach(completedJobs) { job in
                        jobRow(job)
                    }
                }
                .transition(.opacity)
            }
        }
    }

    private func jobRow(_ job: BackgroundJob) -> some View {
        let done = job.isFinishedSuccessfully
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if done {
                    Image(systemName: "checkmark.circle.fill")
                        .font(POTagsTheme.iconRegular)
                        .foregroundStyle(Color.green)
                } else if job.isMinorSkippedCompletion {
                    Image(systemName: "checkmark.circle")
                        .font(POTagsTheme.iconRegular)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(job.title)
                            .font(POTagsTheme.fontBodyStrong)
                        Text(job.requiresUrgentRetryAlert ? "需重试" : (job.isMinorSkippedCompletion ? "跳过 \(job.failedItems) 项" : job.status.displayName))
                            .font(POTagsTheme.fontMicro)
                            .foregroundStyle(statusPillColor(for: job, done: done))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
                    }
                    if !job.currentItemLabel.isEmpty {
                        Text(job.currentItemLabel)
                            .font(POTagsTheme.fontFootnote)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                            .lineLimit(1)
                    }
                }

                Spacer()

                Text(done ? "\(job.totalItems) 项" : job.countLabel)
                    .font(POTagsTheme.fontFootnoteMedium)
                    .monospacedDigit()
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))

                JobRowControls(store: store, job: job)
            }

            if !done {
                ProgressView(value: job.progress)
                    .progressViewStyle(.linear)
                    .accessibilityLabel("\(job.title)进度")
                    .accessibilityValue(job.spokenProgress)
                    .tint(progressTintColor(for: job))
            }
        }
        .padding(16)
        .quietSurfaceCard(cornerRadius: 16)
    }

    private func statusPillColor(for job: BackgroundJob, done: Bool) -> Color {
        if job.status == .failed { return Color.red }
        if job.requiresUrgentRetryAlert { return Color.orange }
        if job.isMinorSkippedCompletion { return POTagsTheme.secondaryText(for: colorScheme) }
        if done { return Color.green }
        return POTagsTheme.secondaryText(for: colorScheme)
    }

    private func progressTintColor(for job: BackgroundJob) -> Color {
        if job.status == .failed { return Color.red }
        if job.failedItems > 0 && job.isHighFailureRate { return Color.orange }
        return POTagsTheme.primaryText(for: colorScheme)
    }

    private var logsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(store.jobsState.logs.prefix(12)) { entry in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(entry.timestamp)
                        .font(POTagsTheme.fontCaption)
                        .monospacedDigit()
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    Text(entry.message)
                        .font(POTagsTheme.fontFootnote)
                        .foregroundStyle(entry.isError ? Color.red : POTagsTheme.primaryText(for: colorScheme))
                    Spacer()
                }
            }
        }
        .padding(16)
        .quietSurfaceCard(cornerRadius: 16)
    }
}
