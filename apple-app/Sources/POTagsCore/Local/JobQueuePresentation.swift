/// Counters come from the scheduler, not the number of assets in the visible grid.
package extension BackgroundJob {
    var isFinishedSuccessfully: Bool { status == .completed && failedItems == 0 }

    var needsAttention: Bool { status == .failed || failedItems > 0 }

    var isTerminalFailure: Bool {
        status == .failed || (status == .completed && failedItems > 0)
    }

    var isHighFailureRate: Bool {
        totalItems > 0 && Double(failedItems) / Double(totalItems) > 0.05
    }

    /// Completed with a tiny fraction of unprocessable/corrupt items (<= 5%):
    /// shown calmly in details with a single-click retry, without a permanent red sidebar alarm.
    var isMinorSkippedCompletion: Bool {
        status == .completed && failedItems > 0 && totalItems > 0 && !isHighFailureRate
    }

    /// Whole-job crash or high failure rate (> 5%) that warrants an urgent footer retry badge.
    var requiresUrgentRetryAlert: Bool {
        status == .failed || (status == .completed && failedItems > 0 && (totalItems == 0 || isHighFailureRate))
    }

    /// A local placeholder is not a daemon identifier. In particular, never
    /// implement a single row's pause by changing the whole library's policy.
    func controlTarget(mode: DataSourceMode, daemonJobs: [BackgroundJob]) -> JobControlTarget? {
        switch mode {
        case .unixSocketRPC: return .daemon(jobId)
        case .goldenFixtures: return .local(jobId)
        case .localFolder:
            switch jobType {
            case "semantic_embed", "thumbnail_gen", "blake3_hash", "video_timeline":
                let rows = daemonJobs.filter { $0.jobType == jobType }
                // A historical aggregate is not a single actionable job.
                guard rows.count == 1, let row = rows.first, row.status == status,
                      !row.jobId.isEmpty else { return nil }
                return .daemon(row.jobId)
            default: return .local(jobId)
            }
        }
    }
}

package enum JobControlTarget: Equatable, Sendable {
    case local(String)
    case daemon(String)
}

package enum JobQueuePresentation {
    /// The local placeholder never progresses for real files. OCR completion
    /// says nothing about video completion; only accept a dedicated counter.
    package static func videoRow(from row: BackgroundJob?) -> BackgroundJob? {
        guard let row, row.jobType == "video_timeline" else { return nil }
        return BackgroundJob(
            jobId: "job-video-timeline",
            jobType: row.jobType,
            title: "视频时间轴与语义解析",
            status: row.status,
            schedulePolicy: row.schedulePolicy,
            totalItems: row.totalItems,
            processedItems: row.processedItems,
            failedItems: row.failedItems,
            currentItemLabel: row.isTerminalFailure ? "视频解析未全部成功" : row.currentItemLabel,
            updatedAt: row.updatedAt
        )
    }

    package static func summary(for status: JobsStatusResult) -> (label: String, progress: Double) {
        let jobs = status.jobs
        let running = jobs.first { $0.status == .running }
        let queued = jobs.first { $0.status == .queued }
        let paused = jobs.first { $0.status == .paused }
        let failed = jobs.first { $0.requiresUrgentRetryAlert }
        let hasMinorSkipped = jobs.contains { $0.isMinorSkippedCompletion }
        if status.globalPolicy == .paused, let suspended = paused ?? running ?? queued {
            return ("已暂停 · \(suspended.title)", suspended.progress)
        }
        if let running {
            let count = running.totalItems > 0 ? "\(running.processedItems)/\(running.totalItems)" : "准备中"
            return ("\(running.title) · \(count)", running.progress)
        }
        if let failed { return ("需重试 · \(failed.title)", failed.progress) }
        if let queued { return ("排队中 · \(queued.title)", queued.progress) }
        if let paused { return ("已暂停 · \(paused.title)", paused.progress) }
        if status.globalPolicy == .paused { return ("后台任务已暂停", 1) }
        return (hasMinorSkipped ? "已完成 · 少量跳过" : "已就绪", 1)
    }
}

/// Allow slow polling to publish while a newer read is pending, but never let
/// an older response replace a newer snapshot or cross an A → B → A switch.
package struct JobRefreshOrder: Sendable {
    package struct Ticket: Sendable {
        fileprivate let session: UInt64
        fileprivate let sequence: UInt64
    }

    package private(set) var session: UInt64 = 0
    private var issued: UInt64 = 0
    private var published: UInt64 = 0

    package init() {}

    package mutating func invalidate() {
        session &+= 1
        issued = 0
        published = 0
    }

    package mutating func begin() -> Ticket {
        issued &+= 1
        return Ticket(session: session, sequence: issued)
    }

    package mutating func accept(_ ticket: Ticket) -> Bool {
        guard ticket.session == session, ticket.sequence > published else { return false }
        published = ticket.sequence
        return true
    }
}
