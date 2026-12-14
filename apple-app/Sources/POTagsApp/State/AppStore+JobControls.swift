import Foundation
import POTagsCore

@MainActor
extension AppStore {
    struct JobScope: Equatable {
        let source: SourceIdentity
        let directory: String
        let daemonID: String?
        let connected: Bool
        let session: UInt64
    }

    var jobScope: JobScope {
        JobScope(source: currentSource, directory: activeLibraryDbDir, daemonID: daemonBridge.daemonLibraryId,
                 connected: rpcConnected, session: jobsState.refreshOrder.session)
    }

    func jobControlTarget(_ job: BackgroundJob) -> JobControlTarget? {
        job.controlTarget(mode: dataSourceMode, daemonJobs: daemonBridge.daemonJobs)
    }

    /// Resolve the displayed row to a real identifier. An aggregate with no
    /// unique backing job must not trigger a policy change or a library reindex.
    func changeJob(_ job: BackgroundJob, retry: Bool, scope: JobScope) async {
        guard !Task.isCancelled, scope == jobScope, !jobsState.statusUnavailable,
              let latest = jobsState.status.jobs.first(where: { $0.jobId == job.jobId }),
              latest.status == job.status, !latest.isFinishedSuccessfully, latest.isTerminalFailure == retry,
              jobsState.status.globalPolicy != .paused,
              let target = jobControlTarget(latest),
              jobsState.pendingJobIDs.insert(job.jobId).inserted else { return }
        defer {
            if scope.session == jobScope.session { jobsState.pendingJobIDs.remove(job.jobId) }
        }
        do {
            switch target {
            case .daemon(let id):
                let params = JobIdParams(jobId: id)
                if retry {
                    _ = try await rpcBackend.jobsRetry(params)
                } else {
                    _ = try await rpcBackend.jobsTogglePause(params)
                }
            case .local(let id):
                if retry, dataSourceMode == .localFolder, job.supportsLocalRerun {
                    await performRerun(job, forceAll: false, scope: scope)
                    return
                } else if retry {
                    await localBackend.retryJob(jobId: id)
                } else {
                    await localBackend.toggleJobPause(jobId: id)
                }
            }
            guard !Task.isCancelled, scope == jobScope else { return }
            await refreshJobs()
            guard !Task.isCancelled, scope == jobScope else { return }
            ensureJobTickerRunning()
        } catch {
            guard !Task.isCancelled, scope == jobScope else { return }
            showToast(error.localizedDescription, isError: true)
        }
    }

    func reanalyzeJob(_ job: BackgroundJob, forceAll: Bool, scope: JobScope) async {
        guard !Task.isCancelled, scope == jobScope, !jobsState.statusUnavailable,
              jobsState.status.globalPolicy != .paused,
              jobsState.status.jobs.contains(where: {
                  $0.jobId == job.jobId && $0.status == job.status && $0.isFinishedSuccessfully == forceAll
              }), jobsState.pendingJobIDs.insert(job.jobId).inserted else { return }
        defer {
            if scope.session == jobScope.session { jobsState.pendingJobIDs.remove(job.jobId) }
        }
        await performRerun(job, forceAll: forceAll, scope: scope)
    }

    private func performRerun(_ job: BackgroundJob, forceAll: Bool, scope: JobScope) async {
        let key: String
        if dataSourceMode == .localFolder {
            switch job.jobId {
            case "job-semantic":
                await reanalyzeSemanticIndex(forceAll: forceAll)
                return
            case "job-ocr":
                startBackgroundAutoOCR(forceAll: forceAll)
                guard rpcConnected, daemonBridge.daemonLibraryId != nil else { return }
                key = "ocr_extract"
            case "job-quality-dedup":
                startBackgroundQualityAndDedup(forceAll: forceAll)
                return
            case "job-faces", "job-face-detect":
                guard shouldUseDaemonPeopleAuthority else {
                    startBackgroundFaceDetection(forceAll: forceAll)
                    return
                }
                key = "faces_sface"
            case "job-thumbnail-gen": key = "thumbnail_gen"
            default: return
            }
        } else if dataSourceMode == .unixSocketRPC {
            key = job.jobType
        } else {
            return
        }
        guard rpcConnected, let libID = effectiveDaemonLibraryId else {
            showToast("本地引擎未连接，请稍后重试", isError: true)
            return
        }
        do {
            let result = try await rpcBackend.jobsReanalyze(
                JobsReanalyzeParams(libraryId: libID, jobType: key, forceAll: forceAll)
            )
            guard !Task.isCancelled, scope == jobScope else { return }
            await refreshJobs()
            guard !Task.isCancelled, scope == jobScope else { return }
            ensureJobTickerRunning()
            let paused = result.status == "paused" || jobsState.status.globalPolicy == .paused
            showToast(paused ? "已排队，恢复后台任务后继续" : "已重新排队：\(job.title)")
        } catch {
            guard !Task.isCancelled, scope == jobScope else { return }
            showToast("重新排队失败：\(error.localizedDescription)", isError: true)
        }
    }
}

extension BackgroundJob {
    var supportsLocalRerun: Bool {
        switch jobId {
        case "job-semantic", "job-ocr", "job-quality-dedup", "job-faces", "job-face-detect", "job-thumbnail-gen":
            return true
        default: return false
        }
    }

    var supportsRPCRerun: Bool {
        switch jobType {
        case "semantic_embed", "ocr_extract", "ai_provenance", "thumbnail_gen", "face_cluster", "faces_sface":
            return true
        default: return false
        }
    }
}
