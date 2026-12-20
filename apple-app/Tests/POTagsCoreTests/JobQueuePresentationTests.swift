import Testing
@testable import POTagsCore

@Suite("Background queue presentation")
struct JobQueuePresentationTests {
    func job(_ type: String = "video_timeline", id: String = "daemon-row",
             status: JobStatus = .completed, failed: Int = 0) -> BackgroundJob {
        BackgroundJob(jobId: id, jobType: type, title: type, status: status, schedulePolicy: .idleOnly,
                      totalItems: 17, processedItems: 12, failedItems: failed,
                      currentItemLabel: "处理中", updatedAt: "2026-12-13T10:31:56Z")
    }

    @Test("OCR completion and an absent daemon row never imply video completion")
    func noSyntheticVideoProgress() {
        #expect(JobQueuePresentation.videoRow(from: nil) == nil)
        #expect(JobQueuePresentation.videoRow(from: job("ocr_extract")) == nil)
    }

    @Test("Actual timeline counters, including partial failures, survive projection")
    func genuineVideoProgress() throws {
        let source = job(failed: 5)
        let row = try #require(JobQueuePresentation.videoRow(from: source))
        #expect(row.jobId == "job-video-timeline")
        #expect(row.totalItems == 17)
        #expect(row.processedItems == 12)
        #expect(row.failedItems == 5)
        #expect(!row.isFinishedSuccessfully)
        #expect(row.isTerminalFailure)
        let status = JobsStatusResult(globalPolicy: .auto, overallProgress: 1, activeSummary: "已就绪", jobs: [row])
        let summary = JobQueuePresentation.summary(for: status)
        #expect(summary.label == "需重试 · 视频时间轴与语义解析")
        #expect(summary.progress == row.progress)
    }

    @Test("Single-row controls resolve daemon IDs and reject missing, ambiguous or stale targets")
    func singleJobRouting() {
        let local = job("semantic_embed", id: "job-semantic", status: .running)
        let daemon = job("semantic_embed", id: "db-id", status: .running)
        let other = job("semantic_embed", id: "other", status: .paused)
        #expect(local.controlTarget(mode: .localFolder, daemonJobs: [daemon]) == .daemon("db-id"))
        #expect(local.controlTarget(mode: .localFolder, daemonJobs: []) == nil)
        #expect(local.controlTarget(mode: .localFolder, daemonJobs: [daemon, other]) == nil)
        #expect(local.controlTarget(mode: .localFolder, daemonJobs: [other]) == nil)
        #expect(daemon.controlTarget(mode: .unixSocketRPC, daemonJobs: []) == .daemon("db-id"))
        #expect(local.controlTarget(mode: .goldenFixtures, daemonJobs: []) == .local("job-semantic"))
        let ocr = job("ocr_extract", id: "job-ocr", status: .paused)
        #expect(ocr.controlTarget(mode: .localFolder, daemonJobs: [daemon]) == .local("job-ocr"))
    }

    @Test("A global pause outranks a stale running row; active failures are not terminal")
    func pausedSummary() {
        let running = job("semantic_embed", status: .running, failed: 1)
        #expect(running.needsAttention)
        #expect(!running.isTerminalFailure)
        let status = JobsStatusResult(globalPolicy: .paused, overallProgress: 1, activeSummary: "", jobs: [running])
        #expect(JobQueuePresentation.summary(for: status).label == "已暂停 · semantic_embed")
    }

    @Test("Late poll results never supersede a published snapshot, even if the same library reopens")
    func refreshOrder() {
        var order = JobRefreshOrder()
        let first = order.begin()
        let second = order.begin()
        let accepted = order.accept(second)
        let lateAccepted = order.accept(first)
        #expect(accepted)
        #expect(!lateAccepted)
        let old = order.begin()
        order.invalidate()
        order.invalidate()
        let new = order.begin()
        let oldAccepted = order.accept(old)
        let newAccepted = order.accept(new)
        #expect(!oldAccepted)
        #expect(newAccepted)
    }

    @Test("Completed jobs with minor skipped items stay calm instead of triggering an urgent retry alarm")
    func minorSkippedCompletionDoesNotTriggerUrgentAlert() {
        let minor = BackgroundJob(
            jobId: "job-thumb", jobType: "thumbnail_gen", title: "离线缩略图生成",
            status: .completed, schedulePolicy: .auto,
            totalItems: 12018, processedItems: 12017, failedItems: 1,
            currentItemLabel: "", updatedAt: "2026-12-20T13:00:00Z"
        )
        #expect(!minor.isFinishedSuccessfully)
        #expect(minor.isTerminalFailure)
        #expect(minor.isMinorSkippedCompletion)
        #expect(!minor.requiresUrgentRetryAlert)
        let minorStatus = JobsStatusResult(globalPolicy: .auto, overallProgress: 1, activeSummary: "", jobs: [minor])
        #expect(JobQueuePresentation.summary(for: minorStatus).label == "已完成 · 少量跳过")

        let severe = BackgroundJob(
            jobId: "job-sem", jobType: "semantic_embed", title: "SigLIP2 开放语义向量",
            status: .completed, schedulePolicy: .auto,
            totalItems: 100, processedItems: 90, failedItems: 10,
            currentItemLabel: "", updatedAt: "2026-12-20T13:00:00Z"
        )
        #expect(!severe.isMinorSkippedCompletion)
        #expect(severe.requiresUrgentRetryAlert)
        let severeStatus = JobsStatusResult(globalPolicy: .auto, overallProgress: 1, activeSummary: "", jobs: [severe])
        #expect(JobQueuePresentation.summary(for: severeStatus).label == "需重试 · SigLIP2 开放语义向量")
    }

    @Test("A pending newer read does not starve a slower but still current poll")
    func overlappingReads() {
        var order = JobRefreshOrder()
        let first = order.begin()
        let second = order.begin()
        let firstAccepted = order.accept(first)
        let nextAccepted = order.accept(second)
        let duplicateAccepted = order.accept(second)
        #expect(firstAccepted)
        #expect(nextAccepted)
        #expect(!duplicateAccepted)
    }
}
