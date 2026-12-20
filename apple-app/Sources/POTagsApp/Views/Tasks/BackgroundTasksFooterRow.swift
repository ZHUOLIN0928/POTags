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
        let stale = jobsState.statusUnavailable
        let paused = status.globalPolicy == .paused || (!jobsState.hasRunningOrQueuedJobs && jobsState.hasPausedJobs)
        let running = paused || stale ? nil : jobsState.runningJob
        let failed = stale ? nil : status.jobs.first(where: { $0.requiresUrgentRetryAlert })
        let summary = stale ? "状态未更新" : status.activeSummary

        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 10) {
                if stale {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
                } else if let running {
                    ProgressView(value: running.progress)
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                        .frame(width: 16, height: 16)
                        .accessibilityLabel(running.title)
                } else if failed != nil {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(Color.red)
                } else {
                    Image(systemName: paused ? "pause.circle" : (jobsState.hasRunningOrQueuedJobs ? "clock" : "checkmark.circle"))
                        .foregroundStyle(.secondary)
                }

                Text(running?.title ?? failed?.title ?? summary)
                    .font(POTagsTheme.fontFootnoteMedium)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let running, !paused {
                    Text(running.progress, format: .percent.precision(.fractionLength(0)))
                        .font(POTagsTheme.fontFootnoteMedium)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } else if failed != nil {
                    Text("需重试").font(POTagsTheme.fontFootnoteMedium).foregroundStyle(Color.red)
                }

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
        .help("\(summary) · \(status.globalPolicy.shortLabel)")
        .accessibilityLabel("后台任务")
        .accessibilityValue("\(summary) · \(status.globalPolicy.shortLabel)")
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            BackgroundTasksPopoverView(store: store, isPresented: $showPopover)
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

    var body: some View {
        let status = store.jobsState.status
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("后台任务")
                    .font(POTagsTheme.fontBodyStrong)
                Spacer()
                Text(store.jobsState.statusUnavailable ? "状态未更新" : status.activeSummary)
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
                let activeJobs = status.jobs.filter { !$0.isFinishedSuccessfully }
                    .sorted { $0.precedesInQueue($1) }
                let completedJobs = status.jobs.filter { $0.isFinishedSuccessfully }

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(activeJobs) { job in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(job.title)
                                        .font(POTagsTheme.fontSubheadlineMedium)
                                        .lineLimit(1)
                                    Spacer()
                                    if (job.status == .running || job.status == .queued), job.failedItems > 0, job.totalItems > 0 {
                                        HStack(spacing: 4) {
                                            Text("\(job.processedItems) / \(job.totalItems)")
                                                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                                            Text("· \(job.failedItems) 跳过/失败")
                                                .foregroundStyle(job.isHighFailureRate ? Color.orange : POTagsTheme.secondaryText(for: colorScheme))
                                        }
                                        .font(POTagsTheme.fontCaption)
                                        .monospacedDigit()
                                    } else {
                                        Text(job.countLabel)
                                            .font(POTagsTheme.fontCaption)
                                            .monospacedDigit()
                                            .foregroundStyle(
                                                job.status == .failed
                                                    ? Color.red
                                                    : (job.failedItems > 0 && job.isHighFailureRate
                                                        ? Color.orange
                                                        : POTagsTheme.secondaryText(for: colorScheme))
                                            )
                                    }
                                    if job.isTerminalFailure, store.jobControlTarget(job) != nil {
                                        let scope = store.jobScope
                                        Button {
                                            Task { await store.changeJob(job, retry: true, scope: scope) }
                                        } label: {
                                            Image(systemName: "arrow.clockwise")
                                                .font(POTagsTheme.iconMicro)
                                        }
                                        .buttonStyle(GhostIconButtonStyle(size: 22, filledBackground: true))
                                        .help("仅重试失败项")
                                        .accessibilityLabel("重试「\(job.title)」失败项")
                                        .disabled(status.globalPolicy == .paused
                                                  || store.jobsState.statusUnavailable
                                                  || store.jobsState.pendingJobIDs.contains(job.jobId))
                                    }
                                }
                                ProgressView(value: job.progress)
                                    .progressViewStyle(.linear)
                                    .accessibilityLabel("\(job.title)进度")
                                    .accessibilityValue(job.spokenProgress)
                                    .tint(
                                        job.status == .failed
                                            ? Color.red
                                            : (job.failedItems > 0 && job.isHighFailureRate
                                                ? Color.orange
                                                : POTagsTheme.primaryText(for: colorScheme))
                                    )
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
                                        .monospacedDigit()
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
                Button("补齐语义索引") {
                    isPresented = false
                    Task { await store.reanalyzeSemanticIndex(forceAll: false) }
                }
                .buttonStyle(InlineTextButtonStyle())
                .disabled(store.jobsState.statusUnavailable || store.dataSourceMode == .goldenFixtures
                          || status.globalPolicy == .paused)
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
