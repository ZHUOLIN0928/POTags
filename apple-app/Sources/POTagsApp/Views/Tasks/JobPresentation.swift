import Foundation
import POTagsCore

/// 后台任务展示文案与合并进度模型：
/// - 统一将底层任务类型映射为自然中文，避免技术术语直接暴露给用户；
/// - 将多个子任务合并为单一宏观进度，供侧栏状态环与渐进展开浮层共用。
struct MergedTasksSummary {
    let activeJobs: [BackgroundJob]
    let completedJobs: [BackgroundJob]
    let progress: Double
    let hasRunningOrQueued: Bool
    let isPaused: Bool
    let hasFailedItems: Bool
    let hasUrgentFailure: Bool
    let isAllComplete: Bool
    let isIdle: Bool
    let headline: String
    let tooltip: String
}

extension JobsStatusResult {
    func mergedSummary(statusUnavailable: Bool) -> MergedTasksSummary {
        let active = jobs.filter { !$0.isFinishedSuccessfully }.sorted { $0.precedesInQueue($1) }
        let completed = jobs.filter { $0.isFinishedSuccessfully }
        let hasRunningOrQueued = jobs.contains { $0.status == .running || $0.status == .queued }
        let hasPaused = jobs.contains { $0.status == .paused }
        let paused = globalPolicy == .paused || (!hasRunningOrQueued && hasPaused)
        let hasFailed = jobs.contains { $0.failedItems > 0 || $0.status == .failed }
        let hasUrgent = jobs.contains { $0.requiresUrgentRetryAlert }
        let allComplete = !jobs.isEmpty && active.isEmpty
        let idle = jobs.isEmpty || allComplete

        let mergedProgress: Double = {
            if active.isEmpty { return 1.0 }
            let sum = active.reduce(0.0) { $0 + $1.progress }
            return min(1.0, max(0.0, sum / Double(active.count)))
        }()

        let pct = Int((mergedProgress * 100.0).rounded())
        let headline: String = {
            if statusUnavailable { return "状态暂未更新" }
            if jobs.isEmpty { return "当前暂无后台任务" }
            if allComplete { return "全部整理完成" }
            if paused { return "整理已暂停 · \(pct)%" }
            if hasRunningOrQueued { return "正在整理资源库 · \(pct)%" }
            if hasFailed { return "部分项目需要重试" }
            return "正在整理资源库 · \(pct)%"
        }()

        let tooltip = statusUnavailable ? "后台状态暂未更新" : "\(headline) · \(globalPolicy.shortLabel)"

        return MergedTasksSummary(
            activeJobs: active,
            completedJobs: completed,
            progress: mergedProgress,
            hasRunningOrQueued: hasRunningOrQueued,
            isPaused: paused,
            hasFailedItems: hasFailed,
            hasUrgentFailure: hasUrgent,
            isAllComplete: allComplete,
            isIdle: idle,
            headline: headline,
            tooltip: tooltip
        )
    }
}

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

    var displayTitle: String {
        switch jobType {
        case "quick_scan": return "整理照片目录"
        case "blake3_hash": return "校验文件完整性"
        case "thumbnail_gen": return "生成预览图"
        case "ocr_extract": return "识别图片文字"
        case "ai_provenance": return "识别拍摄与来源信息"
        case "semantic_embed": return "理解画面内容"
        case "video_timeline": return "分析视频内容"
        case "face_cluster", "faces_sface": return "识别人物"
        case "privacy_guard": return "安全与隐私检查"
        case "quality_dedup": return "筛选重复与模糊照片"
        default:
            return Self.stripTechnicalJargon(from: title)
        }
    }

    var displayDetailLabel: String {
        if isFinishedSuccessfully {
            switch jobType {
            case "quick_scan": return "照片目录已同步"
            case "blake3_hash": return "已完成文件完整性校验"
            case "thumbnail_gen": return "预览图已全部生成"
            case "ocr_extract": return "图片文字已识别完成"
            case "ai_provenance": return "拍摄与来源信息已整理"
            case "semantic_embed": return "画面内容已整理就绪"
            case "video_timeline": return "视频内容已分析完成"
            case "face_cluster", "faces_sface": return "人物识别已完成"
            case "privacy_guard": return "安全与隐私检查完成"
            case "quality_dedup": return "重复与模糊筛选完成"
            default: return "已完成"
            }
        }
        let raw = currentItemLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return "" }
        if raw.contains("未检测到") && raw.contains("模型") {
            return "尚未下载智能识图组件，可在设置 → 模型中下载"
        }
        if raw.contains("已关闭") && raw.contains("模型") {
            return "已在设置中关闭智能识图"
        }
        if raw.contains("闲时推进中") {
            return "空闲时继续整理（切换「全力」可立即完成）"
        }
        if raw.contains("建立画面语义") {
            return "正在理解画面内容 (\(processedItems)/\(totalItems))"
        }
        if raw.contains("语义识别存在失败项") {
            return "部分项目未能完成识别 (\(processedItems)/\(totalItems))"
        }
        if raw.contains("校验") && raw.contains("指纹") {
            return "正在校验文件完整性 (\(processedItems)/\(totalItems))"
        }
        if raw.contains("缩略图") && status != .completed {
            return "正在生成预览图"
        }
        return Self.stripTechnicalJargon(from: raw)
    }

    var spokenProgress: String {
        if requiresUrgentRetryAlert { return failedItems > 0 ? "需重试，失败 \(failedItems) 项" : "需重试" }
        if isMinorSkippedCompletion { return "已完成，跳过 \(failedItems) 项" }
        if status == .running, totalItems > 0 {
            let failure = failedItems > 0 ? "，失败 \(failedItems) 项" : ""
            return "进行中，已处理 \(processedItems) 项，共 \(totalItems) 项\(failure)"
        }
        return status.displayName
    }

    var countLabel: String {
        if status == .failed { return failedItems > 0 ? "失败 \(failedItems) 项" : "需重试" }
        if isMinorSkippedCompletion { return "\(processedItems) / \(totalItems) · 跳过 \(failedItems) 项" }
        if (status == .running || status == .queued), totalItems > 0 {
            return failedItems > 0
                ? "\(processedItems) / \(totalItems) · \(failedItems) 项需重试"
                : "\(processedItems) / \(totalItems)"
        }
        if failedItems > 0 {
            return totalItems > 0 ? "\(processedItems) / \(totalItems) · \(failedItems) 项需重试" : "失败 \(failedItems) 项"
        }
        if status == .paused { return "已暂停" }
        if status == .queued { return "排队中" }
        if totalItems == 0 { return isFinishedSuccessfully ? "已完成" : "准备中" }
        return "\(processedItems) / \(totalItems)"
    }

    private static func stripTechnicalJargon(from text: String) -> String {
        var cleaned = text
        let replacements: [(String, String)] = [
            ("(SigLIP2)", ""),
            ("SigLIP2", ""),
            ("开放语义向量", "画面内容"),
            ("开放语义与物体索引", "画面内容整理"),
            ("开放语义与物体识别", "理解画面内容"),
            ("BLAKE3", "文件完整性"),
            ("OCR", "文字识别"),
            ("≤512px", "")
        ]
        for (target, replacement) in replacements {
            cleaned = cleaned.replacingOccurrences(of: target, with: replacement)
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
