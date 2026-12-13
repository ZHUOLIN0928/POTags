import SwiftUI
import POTagsCore

/// 侧栏底部克制的无玻璃紧凑状态行（同心圆角严格贴合 macOS 27 窗口左下角大曲率）：
/// - `cornerRadius: 16` + `padding(8)` → 外同心圆角 `24pt`，与窗口圆角浑然一体；
/// - 点击弹出 Codex 风格策略 Popover，向上箭头随展开状态平滑旋转。
public struct BackgroundTasksFooterRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    @ViewState private var showPopover: Bool = false

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        let jobsState = store.jobsState
        let status = jobsState.status
        let isRunning = jobsState.runningJob != nil

        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 10) {
                statusGlyph(isRunning: isRunning, progress: status.overallProgress, hasFailed: jobsState.hasFailedJobs)

                VStack(alignment: .leading, spacing: 2) {
                    Text(status.activeSummary)
                        .font(POTagsTheme.fontFootnoteMedium)
                        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                        .lineLimit(1)
                    Text("策略：\(status.globalPolicy.shortLabel)")
                        .font(POTagsTheme.fontMicro)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.up")
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    .rotationEffect(.degrees(showPopover ? 180 : 0))
                    .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: showPopover)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 16, isSelected: showPopover, fillWhenIdle: true))
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .padding(.top, 4)
        .help("后台队列与调度策略")
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            BackgroundTasksPopoverView(store: store, isPresented: $showPopover)
        }
    }

    @ViewBuilder
    private func statusGlyph(isRunning: Bool, progress: Double, hasFailed: Bool) -> some View {
        if isRunning {
            ZStack {
                Circle()
                    .stroke(POTagsTheme.primaryText(for: colorScheme).opacity(0.16), lineWidth: 2)
                Circle()
                    .trim(from: 0, to: max(0.08, min(1.0, progress)))
                    .stroke(POTagsTheme.primaryText(for: colorScheme), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 16, height: 16)
        } else if hasFailed {
            Image(systemName: "exclamationmark.circle")
                .font(POTagsTheme.iconMedium)
                .foregroundStyle(Color.red)
                .frame(width: 16, height: 16)
        } else {
            Image(systemName: "checkmark.circle")
                .font(POTagsTheme.iconMedium)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                .frame(width: 16, height: 16)
        }
    }
}

/// Codex 风格后台调度 Popover
private struct BackgroundTasksPopoverView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    @Binding var isPresented: Bool
    @ViewState private var showCompletedJobs: Bool = false

    private func activePriority(_ status: JobStatus) -> Int {
        switch status {
        case .running: return 0
        case .failed: return 1
        case .queued: return 2
        case .paused: return 3
        case .completed: return 4
        }
    }

    var body: some View {
        let status = store.jobsState.status
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("后台任务")
                    .font(POTagsTheme.fontBodyStrong)
                Spacer()
                Text(status.activeSummary)
                    .font(POTagsTheme.fontCaption)
                    .monospacedDigit()
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }

            PolicySegmentedControl(selected: status.globalPolicy) { policy in
                Task { await store.setJobPolicy(policy) }
            }

            if status.jobs.isEmpty {
                Text("当前暂无后台处理任务")
                    .font(POTagsTheme.fontFootnote)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 10)
            } else {
                let isDone: (BackgroundJob) -> Bool = { job in
                    job.totalItems > 0 && job.failedItems == 0
                        && (job.status == .completed || job.processedItems >= job.totalItems)
                }
                let activeJobs = status.jobs
                    .filter { !isDone($0) }
                    .sorted { lhs, rhs in
                        let lr = activePriority(lhs.status)
                        let rr = activePriority(rhs.status)
                        if lr != rr { return lr < rr }
                        return lhs.progress > rhs.progress
                    }
                let completedJobs = status.jobs.filter { isDone($0) }

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(activeJobs) { job in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(job.title)
                                        .font(POTagsTheme.fontSubheadlineMedium)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(job.processedItems)/\(job.totalItems)")
                                        .font(POTagsTheme.fontCaption)
                                        .monospacedDigit()
                                        .foregroundStyle(job.status == .failed ? Color.red : POTagsTheme.secondaryText(for: colorScheme))
                                }
                                ProgressView(value: job.progress)
                                    .progressViewStyle(.linear)
                                    .tint(job.status == .failed ? Color.red : POTagsTheme.primaryText(for: colorScheme))
                            }
                        }

                        if !completedJobs.isEmpty {
                            Button {
                                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                                    showCompletedJobs.toggle()
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(POTagsTheme.iconSmall)
                                        .foregroundStyle(Color.green)
                                    Text("已完成 (\(completedJobs.count))")
                                        .font(POTagsTheme.fontCaptionSemibold)
                                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(POTagsTheme.iconMicro)
                                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                                        .rotationEffect(.degrees(showCompletedJobs ? 90 : 0))
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10, isSelected: showCompletedJobs, fillWhenIdle: true))

                            if showCompletedJobs {
                                VStack(spacing: 6) {
                                    ForEach(completedJobs) { job in
                                        HStack(spacing: 8) {
                                            Image(systemName: "checkmark.circle.fill")
                                                .font(POTagsTheme.iconSmall)
                                                .foregroundStyle(Color.green)
                                            Text(job.title)
                                                .font(POTagsTheme.fontFootnote)
                                                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                                                .lineLimit(1)
                                            Spacer()
                                            Text("完成")
                                                .font(POTagsTheme.fontCaption)
                                                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                                        }
                                        .padding(.horizontal, 6)
                                    }
                                }
                                .transition(.opacity)
                            }
                        }
                    }
                }
                .frame(maxHeight: 280)
            }

            if let budget = status.resourceBudget {
                HStack(spacing: 10) {
                    Label("\(budget.memoryFootprintMb) MB", systemImage: "memorychip")
                    if let tier = budget.autoTierLabel, status.globalPolicy == .auto {
                        Text(tier)
                            .lineLimit(1)
                    }
                    Spacer()
                    Label(budget.onAcPower ? "电源供电" : "电池模式", systemImage: budget.onAcPower ? "bolt.fill" : "battery.75")
                }
                .font(POTagsTheme.fontMicro)
                .monospacedDigit()
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }

            Divider().opacity(0.45)

            HStack {
                Button("重新语义识别") {
                    isPresented = false
                    Task { await store.reanalyzeSemanticIndex(forceAll: true) }
                }
                .buttonStyle(InlineTextButtonStyle())
                Spacer()
                Button("查看全部活动") {
                    isPresented = false
                    store.selectDestination(.backgroundTasks)
                }
                .buttonStyle(InlineTextButtonStyle(prominent: true))
            }
        }
        .padding(18)
        .frame(width: 344)
    }
}
