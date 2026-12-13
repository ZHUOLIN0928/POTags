import Foundation
import SwiftUI
import POTagsCore

/// 后端任务进度合并、混合语义搜索与深度信号水合（从 `AppStore+DaemonBridge` 解耦）
@MainActor
public extension AppStore {
    func ensureJobTickerRunning() {
        guard jobTickerTask == nil else { return }
        let hasActiveWork = jobsState.hasRunningOrQueuedJobs || daemonBridge.hasRunningOrQueuedDaemonJobs
        guard jobsState.status.globalPolicy != .paused && hasActiveWork else { return }

        let libraryID = activeLibraryId
        let mode = dataSourceMode
        jobTickerTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { break }
                let active = self.jobsState.hasRunningOrQueuedJobs || self.daemonBridge.hasRunningOrQueuedDaemonJobs
                if self.activeLibraryId != libraryID || self.dataSourceMode != mode
                    || self.jobsState.status.globalPolicy == .paused
                    || !active {
                    break
                }
                if mode == .unixSocketRPC {
                    // The Rust scheduler advances independently. Never tick the local prototype here.
                    await self.refreshJobs()
                    continue
                }
                let completedJobs = await self.localBackend.tickBackgroundJobs()
                await self.refreshJobs()
                for job in completedJobs {
                    let msg = job.totalItems > 0
                        ? "\(job.title)已完成 · 共 \(job.totalItems) 项"
                        : "\(job.title)已完成"
                    self.showSuccessToast(msg)
                }
            }
            if !Task.isCancelled { self?.jobTickerTask = nil }
        }
    }

    /// 拉取 `potagsd` 真实任务进度并与本地任务队列合并（优先活跃未完成任务，清晰呈现闲时/全力状态）
    func mergeDaemonJobsIntoLocalStatus(_ base: JobsStatusResult) async -> JobsStatusResult {
        guard dataSourceMode == .localFolder,
              rpcConnected,
              let libId = daemonBridge.daemonLibraryId else {
            return base
        }

        guard let daemonStatus = try? await rpcBackend.jobsStatus(JobsStatusParams(libraryId: libId)) else {
            return base
        }

        daemonBridge.daemonJobs = daemonStatus.jobs
        if let modelsStatus = daemonStatus.modelsStatus {
            daemonBridge.daemonModelsStatus = modelsStatus
        }
        let daemonByType = DaemonJobAggregator.aggregateByType(daemonStatus.jobs)

        var mergedJobs = base.jobs

        if let semJob = daemonByType["semantic_embed"] {
            let sigStatus = (daemonStatus.modelsStatus ?? daemonBridge.daemonModelsStatus)?.status(forKey: "siglip2")
            let sigInstalled = sigStatus?.installed ?? modelDownloads.isReady(.siglip2)
            let sigEnabled = sigStatus?.enabled ?? performancePrefs.enableSigLIP2Pack
            let realStatus: JobStatus = (!sigInstalled || !sigEnabled) && semJob.processedItems < semJob.totalItems
                ? .paused
                : semJob.status
            let isWaitingIdle = (realStatus == .queued || realStatus == .running)
                && semJob.schedulePolicy == .idleOnly
                && daemonStatus.globalPolicy != .immediate
            let failSuffix = semJob.failedItems > 0 ? "（\(semJob.failedItems) 项失败，可点重跑）" : ""
            let label: String = {
                if semJob.totalItems == 0 {
                    return "暂无在线媒体目录 · 请在设置中确认已链接目录"
                }
                if !sigInstalled {
                    return "未检测到 SigLIP2 模型文件，请在设置 → 扩展模型中下载"
                }
                if !sigEnabled {
                    return "已关闭 SigLIP2 模型推理开关"
                }
                if realStatus == .completed && semJob.failedItems == 0 {
                    return "SigLIP2 开放语义与物体索引已就绪（\(semJob.processedItems)/\(semJob.totalItems)）"
                }
                if realStatus == .failed {
                    return "语义识别存在失败项（已成 \(semJob.processedItems)/\(semJob.totalItems)）\(failSuffix)"
                }
                if realStatus == .paused {
                    return !semJob.currentItemLabel.isEmpty ? semJob.currentItemLabel : "已暂停 · 点击继续或手动触发重新识别"
                }
                if isWaitingIdle {
                    return "闲时推进中（\(semJob.processedItems)/\(semJob.totalItems) · 切「全力」立即全速）\(failSuffix)"
                }
                return "正在通过 SigLIP2 建立画面语义与物体索引 (\(semJob.processedItems)/\(semJob.totalItems))\(failSuffix)"
            }()
            let mapped = BackgroundJob(
                jobId: "job-semantic",
                jobType: "semantic_embed",
                title: "开放语义与物体识别 (SigLIP2)",
                status: realStatus,
                schedulePolicy: semJob.schedulePolicy,
                totalItems: semJob.totalItems,
                processedItems: semJob.processedItems,
                failedItems: semJob.failedItems,
                currentItemLabel: label,
                updatedAt: semJob.updatedAt
            )
            if let idx = mergedJobs.firstIndex(where: { $0.jobId == "job-semantic" || $0.jobType == "semantic_embed" }) {
                let prev = mergedJobs[idx]
                mergedJobs[idx] = mapped
                announceDaemonJobCompletionIfNeeded(jobKey: "semantic_embed:\(libId)", wasCompleted: prev.status == .completed, nowJob: mapped)
            } else {
                mergedJobs.insert(mapped, at: 0)
            }
        }

        if let hashJob = daemonByType["blake3_hash"] {
            let mapped = BackgroundJob(
                jobId: "job-blake3",
                jobType: "blake3_hash",
                title: "全量 BLAKE3 完整性晋升",
                status: hashJob.status,
                schedulePolicy: hashJob.schedulePolicy,
                totalItems: hashJob.totalItems,
                processedItems: hashJob.processedItems,
                failedItems: hashJob.failedItems,
                currentItemLabel: hashJob.status == .completed
                    ? "已完成 \(hashJob.processedItems) 项文件指纹校验"
                    : (!hashJob.currentItemLabel.isEmpty ? hashJob.currentItemLabel : "后台校验 BLAKE3 指纹 (\(hashJob.processedItems)/\(hashJob.totalItems))"),
                updatedAt: hashJob.updatedAt
            )
            if let idx = mergedJobs.firstIndex(where: { $0.jobId == "job-blake3" || $0.jobType == "blake3_hash" }) {
                mergedJobs[idx] = mapped
            } else {
                mergedJobs.insert(mapped, at: min(1, mergedJobs.count))
            }
        }

        if let thumbJob = daemonByType["thumbnail_gen"] {
            let mapped = BackgroundJob(
                jobId: "job-thumbnail-gen",
                jobType: "thumbnail_gen",
                title: "离线缩略图与视频封面",
                status: thumbJob.status,
                schedulePolicy: thumbJob.schedulePolicy,
                totalItems: thumbJob.totalItems,
                processedItems: thumbJob.processedItems,
                failedItems: thumbJob.failedItems,
                currentItemLabel: thumbJob.status == .completed
                    ? "离线缩略图已全部就绪"
                    : (!thumbJob.currentItemLabel.isEmpty ? thumbJob.currentItemLabel : "正在生成 ≤512px 离线缩略图"),
                updatedAt: thumbJob.updatedAt
            )
            if let idx = mergedJobs.firstIndex(where: { $0.jobId == "job-thumbnail-gen" || $0.jobType == "thumbnail_gen" }) {
                mergedJobs[idx] = mapped
            } else {
                mergedJobs.insert(mapped, at: min(2, mergedJobs.count))
            }
        }

        let videoTotal = cachedAllAssets.filter { $0.mediaKind == .video }.count
        if videoTotal > 0, let sourceJob = daemonByType["video_timeline"] ?? daemonByType["ocr_extract"] {
            let effectiveSem = mergedJobs.first(where: { $0.jobType == "semantic_embed" })
            let vStatus: JobStatus = sourceJob.jobType == "video_timeline"
                ? sourceJob.status
                : (effectiveSem?.status == .paused && sourceJob.status != .completed ? .paused : sourceJob.status)
            let ratio = Double(sourceJob.processedItems) / Double(max(1, sourceJob.totalItems))
            let estimatedVideoDone = vStatus == .completed
                ? videoTotal
                : min(videoTotal, Int((ratio * Double(videoTotal)).rounded(.down)))
            let isWaitingIdle = (vStatus == .queued || vStatus == .running)
                && sourceJob.schedulePolicy == .idleOnly
                && daemonStatus.globalPolicy != .immediate
            let vLabel: String = {
                if vStatus == .completed { return "已完成 \(videoTotal) 段视频抽帧、时间轴与语义索引" }
                if vStatus == .paused { return "已暂停 · 等待语义模型就绪或手动继续" }
                if isWaitingIdle {
                    return "闲时推进中（空闲 \(performancePrefs.idleThresholdSeconds) 秒自动继续 · 点右上「全力」立即解析）"
                }
                return "AVFoundation 关键帧抽帧与时间轴语义索引 (\(estimatedVideoDone)/\(videoTotal))"
            }()
            let videoJob = BackgroundJob(
                jobId: "job-video-timeline",
                jobType: "video_timeline",
                title: "视频时间轴与语义解析",
                status: vStatus,
                schedulePolicy: sourceJob.schedulePolicy,
                totalItems: videoTotal,
                processedItems: estimatedVideoDone,
                failedItems: 0,
                currentItemLabel: vLabel,
                updatedAt: sourceJob.updatedAt
            )
            if let idx = mergedJobs.firstIndex(where: { $0.jobId == "job-video-timeline" }) {
                let prev = mergedJobs[idx]
                mergedJobs[idx] = videoJob
                announceDaemonJobCompletionIfNeeded(jobKey: "video_timeline:\(libId)", wasCompleted: prev.status == .completed, nowJob: videoJob)
            } else {
                mergedJobs.insert(videoJob, at: min(3, mergedJobs.count))
            }
        }

        let mergedBudget: ResourceBudget? = {
            let localSnap = SystemResourceMetrics.sample()
            if var db = daemonStatus.resourceBudget {
                db.memoryFootprintMb = localSnap.processFootprintMB + max(0, db.memoryFootprintMb)
                db.externalCacheUsedMb = max(db.externalCacheUsedMb, base.resourceBudget?.externalCacheUsedMb ?? 0)
                if db.cpuUsagePct == nil { db.cpuUsagePct = localSnap.systemCPUUsagePct }
                if db.availableMemoryPct == nil { db.availableMemoryPct = localSnap.availableMemoryPct }
                return db
            }
            return base.resourceBudget
        }()
        return JobsStatusResult(
            globalPolicy: base.globalPolicy,
            overallProgress: base.overallProgress,
            activeSummary: base.activeSummary,
            resourceBudget: mergedBudget,
            jobs: mergedJobs
        )
    }

    private func announceDaemonJobCompletionIfNeeded(jobKey: String, wasCompleted: Bool, nowJob: BackgroundJob) {
        guard !wasCompleted, nowJob.status == .completed, nowJob.totalItems > 0 else { return }
        guard daemonBridge.announcedCompletedDaemonJobKeys.insert(jobKey).inserted else { return }
        showSuccessToast("\(nowJob.title)已完成 · 共 \(nowJob.totalItems) 项")
    }

    /// 混合语义搜索：向 `potagsd` 发起 SigLIP2 + FTS5 + 个人原型混合查询，按 `abs_path` 精准映射回本地资产并透传视频直出跳转时间戳
    func queryDaemonHybridSearch(
        query: String,
        albumFilterId: String?,
        existingLocalItems: [AssetSummary]
    ) async -> (merged: [AssetSummary], semanticHitIds: Set<String>) {
        daemonBridge.matchedVideoSegmentsByAssetId.removeAll()
        guard dataSourceMode == .localFolder,
              rpcConnected,
              let libId = daemonBridge.daemonLibraryId else {
            return (existingLocalItems, [])
        }
        let scope = searchHighlightState.scope
        guard scope == .all || scope == .semantic || scope == .object || scope == .text else {
            return (existingLocalItems, [])
        }

        var filters: SearchFilters? = nil
        if albumFilterId == "smart-videos" || gridFilter.mediaType == .video {
            filters = SearchFilters(mediaKind: .video)
        } else if albumFilterId == "smart-photos" || gridFilter.mediaType == .photo {
            filters = SearchFilters(mediaKind: .photo)
        }

        guard let rpcResult = try? await rpcBackend.searchQuery(
            SearchQueryParams(libraryId: libId, query: query, filters: filters, limit: 160)
        ), !rpcResult.items.isEmpty else {
            return (existingLocalItems, [])
        }

        var localByFilename: [String: [AssetSummary]] = [:]
        for asset in cachedAllAssets {
            localByFilename[asset.primaryFilename.lowercased(), default: []].append(asset)
        }

        var existingSet = Set(existingLocalItems.map(\.assetId))
        var merged = existingLocalItems
        var semanticHits: Set<String> = []

        for rpcItem in rpcResult.items {
            guard let localAsset = await resolveLocalAsset(forDaemonItem: rpcItem, localByFilename: localByFilename) else {
                continue
            }
            semanticHits.insert(localAsset.assetId)
            if let seg = rpcItem.matchedSegment {
                daemonBridge.matchedVideoSegmentsByAssetId[localAsset.assetId] = seg
            }
            if existingSet.insert(localAsset.assetId).inserted {
                merged.append(localAsset)
            }
        }

        return (merged, semanticHits)
    }

    /// 水合后端独有深度信号（视频时间轴/字幕、自动中文标签、个人原型、YOLOX 物体框、经 OCR 净化的隐私/票据分级）
    func hydrateDaemonSignalsIfNeeded(
        for localAsset: AssetSummary,
        baseDetail: AssetsDetailResult
    ) async -> AssetsDetailResult {
        guard dataSourceMode == .localFolder,
              rpcConnected,
              let libId = daemonBridge.daemonLibraryId else {
            return baseDetail
        }

        guard let daemonAssetId = await resolveDaemonAssetId(for: localAsset, libraryId: libId) else {
            return baseDetail
        }

        let daemonDetail: AssetsDetailResult
        if let cached = daemonBridge.daemonDetailCache[daemonAssetId],
           !cached.signals.isEmpty {
            daemonDetail = cached
        } else if let fetched = try? await rpcBackend.assetsDetail(AssetsDetailParams(assetId: daemonAssetId)) {
            recordDaemonDetailPaths(fetched)
            daemonDetail = fetched
        } else {
            return baseDetail
        }

        let localOCR = baseDetail.signals.first(where: { $0.signalType == "ocr_text" })?.textSummary
            ?? daemonDetail.signals.first(where: { $0.signalType == "ocr_text" })?.textSummary

        var mergedSignals = baseDetail.signals
        var seenKeys = Set(mergedSignals.map { "\($0.signalType)::\($0.extractorName)" })
        for sig in daemonDetail.signals {
            let key = "\(sig.signalType)::\(sig.extractorName)"
            if seenKeys.insert(key).inserted {
                if sig.extractorName == "potags_privacy_guard" {
                    mergedSignals.append(DocumentAndQRClassifier.sanitizeDaemonPrivacySignal(sig, ocrText: localOCR))
                } else {
                    mergedSignals.append(sig)
                }
            }
        }

        var mergedAsset = baseDetail.asset
        if (mergedAsset.locationLabel == nil || mergedAsset.locationLabel?.isEmpty == true),
           let backendLoc = daemonDetail.asset.locationLabel, !backendLoc.isEmpty {
            mergedAsset.locationLabel = backendLoc
        }

        return AssetsDetailResult(
            asset: mergedAsset,
            files: baseDetail.files,
            signals: mergedSignals
        )
    }

    // MARK: - Manual Semantic & Pipeline Re-Analysis

    /// 手动触发全库重新做一遍语义识别（`forceAll: true`）或仅补做缺失与失败项（`forceAll: false`）
    func reanalyzeSemanticIndex(forceAll: Bool) async {
        modelDownloads.refresh(modelDir: resolveDaemonModelDir())
        guard modelDownloads.inventory.siglip2Ready else {
            showToast("SigLIP2 语义模型未就绪，请先在「设置 → 本地模型」下载后再试", isError: true)
            return
        }

        if !rpcConnected || daemonBridge.daemonLibraryId == nil || (daemonBridge.daemonRoots.isEmpty && !watchRoots.isEmpty) {
            await syncLocalLibraryToDaemon(rootPaths: watchRoots.map(\.absPath))
        }
        guard rpcConnected, let libId = daemonBridge.daemonLibraryId else {
            showToast("本地语义引擎未连接，请稍后重试", isError: true)
            return
        }

        do {
            let res = try await rpcBackend.jobsReanalyze(
                JobsReanalyzeParams(libraryId: libId, jobType: "semantic_embed", forceAll: forceAll)
            )
            daemonBridge.announcedCompletedDaemonJobKeys.remove("semantic_embed:\(libId)")
            daemonBridge.announcedCompletedDaemonJobKeys.remove("video_timeline:\(libId)")
            daemonBridge.daemonDetailCache.removeAll()
            await refreshJobs()
            ensureJobTickerRunning()
            if res.onlineTotal == 0 {
                showToast("当前引擎暂无在线媒体目录，请先在设置中链接目录", isError: true)
            } else if forceAll {
                showSuccessToast("已重置语义向量，开始全库重新做语义识别（共 \(res.onlineTotal) 项）")
            } else {
                showSuccessToast("已重新排队补做缺失与失败的语义识别（共 \(res.onlineTotal) 项）")
            }
        } catch {
            showToast("触发语义重识别失败：\(error.localizedDescription)", isError: true)
        }
    }

    /// 针对后台任务页任意可重跑任务执行手动重识别 / 补跑
    func reanalyzeJob(_ job: BackgroundJob, forceAll: Bool) async {
        switch job.jobId {
        case "job-semantic", "job-video-timeline":
            await reanalyzeSemanticIndex(forceAll: forceAll)
        case "job-ocr":
            startBackgroundAutoOCR(forceAll: forceAll)
            if rpcConnected, let libId = daemonBridge.daemonLibraryId {
                _ = try? await rpcBackend.jobsReanalyze(
                    JobsReanalyzeParams(libraryId: libId, jobType: "ocr_extract", forceAll: forceAll)
                )
            }
            showToast(forceAll ? "已启动全库重新文字识别 (OCR)" : "已继续补做未完成的文字识别")
        case "job-quality-dedup":
            startBackgroundQualityAndDedup(forceAll: forceAll)
            showToast(forceAll ? "已启动全库重新画质与重复检测" : "已继续画质与重复检测")
        case "job-faces", "job-face-detect":
            if shouldUseDaemonPeopleAuthority, let libId = effectiveDaemonLibraryId {
                _ = try? await rpcBackend.jobsReanalyze(
                    JobsReanalyzeParams(libraryId: libId, jobType: "faces_sface", forceAll: forceAll)
                )
                await refreshJobs()
                ensureJobTickerRunning()
                showToast(forceAll ? "已重置人脸模型缓存，开始全库重新识别" : "已继续补做未完成的人脸识别")
            } else {
                startBackgroundFaceDetection(forceAll: forceAll)
                showToast(forceAll ? "已启动全库重新人脸识别" : "已继续人脸识别")
            }
        case "job-thumbnail-gen":
            if rpcConnected, let libId = daemonBridge.daemonLibraryId {
                _ = try? await rpcBackend.jobsReanalyze(
                    JobsReanalyzeParams(libraryId: libId, jobType: "thumbnail_gen", forceAll: forceAll)
                )
                await refreshJobs()
                ensureJobTickerRunning()
                showToast("已重新排队生成离线缩略图")
            }
        default:
            if dataSourceMode == .unixSocketRPC {
                _ = try? await rpcBackend.jobsReanalyze(
                    JobsReanalyzeParams(libraryId: activeLibraryId, jobType: job.jobType, forceAll: forceAll)
                )
                await refreshJobs()
            } else {
                await retryJob(jobId: job.jobId)
            }
        }
    }
}
