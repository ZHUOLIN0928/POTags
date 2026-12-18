import SwiftUI
import POTagsCore

struct JobRowControls: View {
    @Bindable var store: AppStore
    let job: BackgroundJob
    @ViewState private var confirmRerun = false
    @ViewState private var confirmationScope: AppStore.JobScope?

    var body: some View {
        let scope = store.jobScope
        let target = store.jobControlTarget(job)
        let canReanalyze = store.dataSourceMode == .unixSocketRPC
            ? job.supportsRPCRerun : (store.dataSourceMode == .localFolder && job.supportsLocalRerun)
        let globallyPaused = store.jobsState.status.globalPolicy == .paused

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
                .accessibilityLabel("\(action)「\(job.title)」")
                .help(globallyPaused ? "请先恢复全局调度" : "\(action)此任务")
            }

            if job.isTerminalFailure && target != nil {
                Button {
                    Task { await store.changeJob(job, retry: true, scope: scope) }
                } label: {
                    Image(systemName: "arrow.clockwise").font(POTagsTheme.iconSmall)
                }
                .buttonStyle(GhostIconButtonStyle(size: 30, filledBackground: true))
                .accessibilityLabel("重试「\(job.title)」")
                .help("重试此任务")
            } else if canReanalyze && !job.isTerminalFailure {
                Button {
                    if job.isFinishedSuccessfully {
                        confirmationScope = scope
                        confirmRerun = true
                    } else {
                        Task { await store.reanalyzeJob(job, forceAll: false, scope: scope) }
                    }
                } label: {
                    Image(systemName: "arrow.clockwise").font(POTagsTheme.iconSmall)
                }
                .buttonStyle(GhostIconButtonStyle(size: 30, filledBackground: true))
                .accessibilityLabel("\(job.isFinishedSuccessfully ? "重新处理全部" : "补做缺失项")：\(job.title)")
                .help(job.isFinishedSuccessfully ? "重新处理全部项目…" : "补做缺失与失败项")
                .confirmationDialog("重新处理「\(job.title)」的全部项目？", isPresented: $confirmRerun) {
                    Button("重新处理全部", role: .destructive) {
                        guard let original = confirmationScope else { return }
                        Task { await store.reanalyzeJob(job, forceAll: true, scope: original) }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("将重建此任务的已有分析结果，不会修改原片。")
                }
            }
        }
        // Older engines implicitly resume the entire queue on retry.
        .disabled(globallyPaused || store.jobsState.statusUnavailable || store.jobsState.pendingJobIDs.contains(job.jobId))
    }
}
