import POTagsCore

/// Keep the popover and the full queue consistent, including empty jobs and
/// batches that have iterated all items but still contain failures.
extension BackgroundJob {
    private var displayOrder: Int {
        if status == .running { return 0 }
        if needsAttention { return 1 }
        return status == .queued ? 2 : 3
    }

    func precedesInQueue(_ other: BackgroundJob) -> Bool {
        if displayOrder != other.displayOrder { return displayOrder < other.displayOrder }
        if progress != other.progress { return progress > other.progress }
        return jobId < other.jobId
    }

    var spokenProgress: String {
        if requiresUrgentRetryAlert { return failedItems > 0 ? "需重试，失败 \(failedItems) 项" : "需重试" }
        if isMinorSkippedCompletion { return "已完成，跳过 \(failedItems) 项" }
        if status == .running, totalItems > 0 {
            let failure = failedItems > 0 ? "，失败 \(failedItems) 项" : ""
            return "运行中，已处理 \(processedItems) 项，共 \(totalItems) 项\(failure)"
        }
        return status.displayName
    }

    var countLabel: String {
        if status == .failed { return failedItems > 0 ? "失败 \(failedItems) 项" : "需重试" }
        if isMinorSkippedCompletion { return "\(processedItems) / \(totalItems) · 跳过 \(failedItems) 项" }
        if (status == .running || status == .queued), totalItems > 0 {
            return failedItems > 0
                ? "\(processedItems) / \(totalItems) · \(failedItems) 跳过/失败"
                : "\(processedItems) / \(totalItems)"
        }
        if failedItems > 0 {
            return totalItems > 0 ? "\(processedItems) / \(totalItems) · \(failedItems) 跳过/失败" : "失败 \(failedItems) 项"
        }
        if status == .paused { return "已暂停" }
        if status == .queued { return "排队中" }
        if totalItems == 0 { return isFinishedSuccessfully ? "已完成" : "准备中" }
        return "\(processedItems) / \(totalItems)"
    }
}
