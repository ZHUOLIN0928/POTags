import SwiftUI
import POTagsCore

/// 侧栏底部胶囊内的紧凑全局进度环按钮：
/// - 将所有后台任务合并为一个宏观环形进度；空闲时呈克制静态环，仅存在失败项时出现小角标；
/// - 点击弹出渐进披露式任务浮层（先看合并总进度，按需展开各项详情）。
public struct BackgroundTasksFooterRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore

    @ViewState private var showPopover: Bool = false

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        let jobsState = store.jobsState
        let stale = jobsState.statusUnavailable
        let summary = jobsState.status.mergedSummary(statusUnavailable: stale)

        Button {
            showPopover.toggle()
        } label: {
            ZStack(alignment: .topTrailing) {
                progressRingGlyph(summary: summary, stale: stale)

                if !stale && summary.hasFailedItems {
                    Circle()
                        .fill(summary.hasUrgentFailure ? Color.red : Color.orange)
                        .frame(width: 6.5, height: 6.5)
                        .overlay(
                            Circle()
                                .stroke(POTagsTheme.surface(for: colorScheme), lineWidth: 1.2)
                        )
                        .offset(x: 2, y: -2)
                }
            }
        }
        .buttonStyle(GhostIconButtonStyle(size: 30, filledBackground: showPopover))
        .help(summary.tooltip)
        .accessibilityLabel("后台整理进度")
        .accessibilityValue(summary.tooltip)
        .popover(isPresented: $showPopover, arrowEdge: .top) {
            BackgroundTasksPopoverView(store: store, isPresented: $showPopover)
        }
    }

    @ViewBuilder
    private func progressRingGlyph(summary: MergedTasksSummary, stale: Bool) -> some View {
        let trackColor = POTagsTheme.primaryText(for: colorScheme).opacity(0.15)
        let ringSize: CGFloat = 17

        if stale {
            Image(systemName: "exclamationmark.triangle")
                .font(POTagsTheme.iconSmall)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                .frame(width: ringSize, height: ringSize)
        } else if !summary.isIdle {
            ZStack {
                Circle()
                    .stroke(trackColor, lineWidth: 2.2)
                Circle()
                    .trim(from: 0, to: max(0.08, summary.progress))
                    .stroke(
                        summary.isPaused ? POTagsTheme.secondaryText(for: colorScheme) : Color.accentColor,
                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .animation(POTagsTheme.springSelect, value: summary.progress)

                if summary.isPaused {
                    Image(systemName: "pause.fill")
                        .font(POTagsTheme.fontMicro)
                        .scaleEffect(0.58)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                }
            }
            .frame(width: ringSize, height: ringSize)
        } else {
            ZStack {
                Circle()
                    .stroke(POTagsTheme.secondaryText(for: colorScheme).opacity(0.36), lineWidth: 1.6)
                Image(systemName: "checkmark")
                    .font(POTagsTheme.iconMicro)
                    .scaleEffect(0.75)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }
            .frame(width: ringSize, height: ringSize)
        }
    }
}

/// 渐进披露后台进度浮层：默认只呈现合并总进度与调度开关，按需展开分项列表
private struct BackgroundTasksPopoverView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    @Binding var isPresented: Bool

    @ViewState private var showPerTaskDetails: Bool = false

    var body: some View {
        let status = store.jobsState.status
        let stale = store.jobsState.statusUnavailable
        let summary = status.mergedSummary(statusUnavailable: stale)

        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text(summary.headline)
                        .font(POTagsTheme.fontBodyStrong)
                        .monospacedDigit()
                    Spacer()
                    if !stale && summary.hasFailedItems {
                        Text("需关注")
                            .font(POTagsTheme.fontMicro)
                            .foregroundStyle(summary.hasUrgentFailure ? Color.red : Color.orange)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
                    }
                }

                if !stale && !summary.isIdle {
                    ProgressView(value: summary.progress)
                        .progressViewStyle(.linear)
                        .tint(summary.isPaused ? POTagsTheme.secondaryText(for: colorScheme) : Color.accentColor)
                }
            }

            PolicySegmentedControl(selected: status.globalPolicy) { policy in
                Task { await store.setJobPolicy(policy) }
            }

            if !status.jobs.isEmpty {
                Button {
                    withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                        showPerTaskDetails.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text("查看各项进度")
                            .font(POTagsTheme.fontSubheadlineMedium)
                            .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                        Spacer()
                        Text("\(status.jobs.count) 项")
                            .font(POTagsTheme.fontCaption)
                            .monospacedDigit()
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        Image(systemName: "chevron.right")
                            .font(POTagsTheme.iconMicro)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                            .rotationEffect(.degrees(showPerTaskDetails ? 90 : 0))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                }
                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10, isSelected: showPerTaskDetails, fillWhenIdle: true))

                if showPerTaskDetails {
                    perTaskList(summary: summary, status: status)
                        .transition(.opacity)
                }
            }

            Divider().opacity(0.45)

            HStack {
                Spacer()
                Button("查看全部活动") {
                    isPresented = false
                    store.selectDestination(.backgroundTasks)
                }
                .buttonStyle(InlineTextButtonStyle(prominent: true))
            }
        }
        .padding(18)
        .frame(width: 332)
    }

    @ViewBuilder
    private func perTaskList(summary: MergedTasksSummary, status: JobsStatusResult) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(summary.activeJobs) { job in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(job.displayTitle)
                                .font(POTagsTheme.fontSubheadlineMedium)
                                .lineLimit(1)
                            Spacer()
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

                            if (job.failedItems > 0 || job.status == .failed),
                               job.isTerminalFailure,
                               store.jobControlTarget(job) != nil {
                                let scope = store.jobScope
                                Button {
                                    Task { await store.changeJob(job, retry: true, scope: scope) }
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                        .font(POTagsTheme.iconMicro)
                                }
                                .buttonStyle(GhostIconButtonStyle(size: 22, filledBackground: true))
                                .help("重试失败项")
                                .accessibilityLabel("重试「\(job.displayTitle)」失败项")
                                .disabled(status.globalPolicy == .paused
                                          || store.jobsState.statusUnavailable
                                          || store.jobsState.pendingJobIDs.contains(job.jobId))
                            }
                        }

                        ProgressView(value: job.progress)
                            .progressViewStyle(.linear)
                            .accessibilityLabel("\(job.displayTitle)进度")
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

                ForEach(summary.completedJobs) { job in
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(POTagsTheme.iconSmall)
                            .foregroundStyle(Color.green)
                        Text(job.displayTitle)
                            .font(POTagsTheme.fontFootnote)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                            .lineLimit(1)
                        Spacer()
                        Text("完成")
                            .font(POTagsTheme.fontCaption)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    }
                }
            }
        }
        .frame(maxHeight: 240)
    }
}
