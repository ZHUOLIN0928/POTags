import SwiftUI
import POTagsCore

public enum TaskStatusFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case active = "进行中"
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

    public init(store: AppStore, leadingSafeInset: CGFloat = 0) {
        self.store = store
        self.leadingSafeInset = leadingSafeInset
    }

    private func priorityRank(_ status: JobStatus) -> Int {
        switch status {
        case .running: return 0
        case .failed: return 1
        case .queued: return 2
        case .paused: return 3
        case .completed: return 4
        }
    }

    private func isEffectivelyCompleted(_ job: BackgroundJob) -> Bool {
        job.totalItems > 0 && job.failedItems == 0
            && (job.status == .completed || job.processedItems >= job.totalItems)
    }

    private func isReanalyzable(_ job: BackgroundJob) -> Bool {
        let ids: Set<String> = ["job-semantic", "job-video-timeline", "job-ocr", "job-quality-dedup", "job-face-detect", "job-thumbnail-gen"]
        let types: Set<String> = ["semantic_embed", "ocr_extract", "ai_provenance", "thumbnail_gen", "video_timeline"]
        return ids.contains(job.jobId) || types.contains(job.jobType)
    }

    private var activeJobs: [BackgroundJob] {
        store.jobsState.status.jobs
            .filter { !isEffectivelyCompleted($0) }
            .sorted { lhs, rhs in
                let lr = priorityRank(lhs.status)
                let rr = priorityRank(rhs.status)
                if lr != rr { return lr < rr }
                return lhs.progress > rhs.progress
            }
    }

    private var completedJobs: [BackgroundJob] {
        store.jobsState.status.jobs.filter { isEffectivelyCompleted($0) }
    }

    private var filteredJobs: [BackgroundJob] {
        switch statusFilter {
        case .all:
            return activeJobs + completedJobs
        case .active:
            return activeJobs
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
                    HStack(spacing: 12) {
                        statusFilterBar
                        Spacer()
                        semanticReanalyzeMenu
                        PolicySegmentedControl(selected: status.globalPolicy) { policy in
                            Task { await store.setJobPolicy(policy) }
                        }
                        .frame(width: 312)
                    }

                    if let budget = status.resourceBudget {
                        HStack(spacing: 20) {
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
                            Spacer()
                        }
                        .padding(16)
                        .quietSurfaceCard(cornerRadius: 16)
                    }

                    if filteredJobs.isEmpty {
                        POTagsEmptyStateView(
                            symbol: "checkmark.circle",
                            title: "当前筛选下暂无任务",
                            subtitle: "后台索引、BLAKE3 校验、OCR、人脸检测与导出任务会在这里实时呈现进度。"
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
                        logsSection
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
                        Text(status.activeSummary)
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
                }
                .padding(.leading, 24 + leadingSafeInset)
                .padding(.trailing, 24)
                .padding(.top, 14)
            }
        }
    }

    private var semanticReanalyzeMenu: some View {
        Menu {
            Button {
                Task { await store.reanalyzeSemanticIndex(forceAll: false) }
            } label: {
                Label("仅补做缺失与失败项", systemImage: "arrow.triangle.2.circlepath")
            }
            Button {
                Task { await store.reanalyzeSemanticIndex(forceAll: true) }
            } label: {
                Label("全库重新做一遍语义识别", systemImage: "sparkles")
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
        .help("手动补跑缺失项，或清空旧向量后全库重新做一遍语义识别")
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
                    Text(showCompletedSection ? "收起" : "展开")
                        .font(POTagsTheme.fontCaption)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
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
        let done = isEffectivelyCompleted(job)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if done {
                    Image(systemName: "checkmark.circle.fill")
                        .font(POTagsTheme.iconRegular)
                        .foregroundStyle(Color.green)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(job.title)
                            .font(POTagsTheme.fontBodyStrong)
                        Text(done ? "已完成" : job.status.displayName)
                            .font(POTagsTheme.fontMicro)
                            .foregroundStyle(job.status == .failed ? Color.red : (done ? Color.green : POTagsTheme.secondaryText(for: colorScheme)))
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

                Text(done ? "已完成 · \(job.totalItems)" : "\(job.processedItems) / \(job.totalItems)")
                    .font(POTagsTheme.fontFootnoteMedium)
                    .monospacedDigit()
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))

                if !done {
                    Button {
                        Task { await store.toggleJobPause(jobId: job.jobId) }
                    } label: {
                        Image(systemName: (job.status == .running || job.status == .queued) ? "pause.fill" : "play.fill")
                            .font(POTagsTheme.iconSmall)
                    }
                    .buttonStyle(GhostIconButtonStyle(size: 30, filledBackground: true))
                    .help((job.status == .running || job.status == .queued) ? "暂停任务" : "继续任务")
                }

                if job.status == .failed || job.failedItems > 0 || isReanalyzable(job) {
                    Button {
                        Task { await store.reanalyzeJob(job, forceAll: done) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(POTagsTheme.iconSmall)
                    }
                    .buttonStyle(GhostIconButtonStyle(size: 30, filledBackground: true))
                    .help(done ? "重新识别全部项目" : "重试缺失与失败项")
                }
            }

            if !done {
                ProgressView(value: job.progress)
                    .progressViewStyle(.linear)
                    .tint(job.status == .failed ? Color.red : POTagsTheme.primaryText(for: colorScheme))
            }
        }
        .padding(16)
        .quietSurfaceCard(cornerRadius: 16)
    }

    private var logsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("近期事件日志")
                .font(POTagsTheme.fontCaptionSemibold)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))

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
}
