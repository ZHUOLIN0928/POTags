import SwiftUI
import POTagsCore

/// 任务行行内控制：默认仅提供暂停/继续；仅当存在失败项时显示重试按钮，避免平时堆砌维护按钮
struct JobRowControls: View {
    @Bindable var store: AppStore
    let job: BackgroundJob

    var body: some View {
        let scope = store.jobScope
        let target = store.jobControlTarget(job)
        let canReanalyze = store.dataSourceMode == .unixSocketRPC
            ? job.supportsRPCRerun : (store.dataSourceMode == .localFolder && job.supportsLocalRerun)
        let globallyPaused = store.jobsState.status.globalPolicy == .paused
        let hasFailure = job.failedItems > 0 || job.status == .failed

        Group {
            if !job.isFinishedSuccessfully && !job.isTerminalFailure, target != nil {
                let paused = job.status == .paused
                let action = paused ? "继续" : "暂停"
                Button {
                    Task { await store.changeJob(job, retry: false, scope: scope) }
                } label: {
                    Image(systemName: paused ? "play.fill" : "pause.fill")
                        .font(POTagsTheme.iconSmall)
                }
                .buttonStyle(GhostIconButtonStyle(size: 30, filledBackground: true))
                .accessibilityLabel("\(action)「\(job.displayTitle)」")
                .help(globallyPaused ? "请先恢复全局调度" : "\(action)此任务")
            }

            if hasFailure {
                if job.isTerminalFailure, target != nil {
                    Button {
                        Task { await store.changeJob(job, retry: true, scope: scope) }
                    } label: {
                        Label("重试失败项", systemImage: "arrow.clockwise")
                            .font(POTagsTheme.fontCaptionSemibold)
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .accessibilityLabel("重试「\(job.displayTitle)」失败项")
                    .help("仅重试失败项")
                } else if canReanalyze {
                    Button {
                        Task { await store.reanalyzeJob(job, forceAll: false, scope: scope) }
                    } label: {
                        Label("补做失败项", systemImage: "arrow.clockwise")
                            .font(POTagsTheme.fontCaptionSemibold)
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .accessibilityLabel("补做「\(job.displayTitle)」失败项")
                    .help("补做失败或跳过项")
                }
            }
        }
        // Older engines implicitly resume the entire queue on retry.
        .disabled(globallyPaused || store.jobsState.statusUnavailable || store.jobsState.pendingJobIDs.contains(job.jobId))
    }
}
