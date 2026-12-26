import Foundation
import SwiftUI
import POTagsCore

/// 后端任务进度合并、混合语义搜索与深度信号水合（从 `AppStore+DaemonBridge` 解耦）
@MainActor
public extension AppStore {
    /// 订阅 `potagsd` 持久多路复用 UDS 服务端推送通知（`events.jobs_changed`），大幅降低前台轮询频率
    func subscribeToDaemonEvents() async {
        guard rpcConnected else { return }
        await rpcBackend.setEventNotificationHandler { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleDaemonPushEvent()
            }
        }
        do {
            let res = try await rpcBackend.eventsSubscribe()
            daemonBridge.isEventStreamSubscribed = res.subscribed
        } catch {
            daemonBridge.isEventStreamSubscribed = false
        }
    }

    private func handleDaemonPushEvent() {
        guard rpcConnected else { return }
        let now = Date()
        if now.timeIntervalSince(daemonBridge.lastPushEventRefreshAt) < 0.5 { return }
        daemonBridge.lastPushEventRefreshAt = now
        daemonBridge.pushRefreshTask?.cancel()
        let libraryID = activeLibraryId
        let mode = dataSourceMode
        daemonBridge.pushRefreshTask = Task(priority: .utility) { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.refreshJobs()
            guard !Task.isCancelled, self.activeLibraryId == libraryID, self.dataSourceMode == mode else { return }
            if mode == .unixSocketRPC,
               let albumsRes = try? await self.rpcBackend.albumsList(AlbumsListParams(libraryId: libraryID)) {
                guard !Task.isCancelled, self.activeLibraryId == libraryID else { return }
                if self.smartAlbums != albumsRes.smartAlbums { self.smartAlbums = albumsRes.smartAlbums }
                if self.userAlbums != albumsRes.userAlbums { self.userAlbums = albumsRes.userAlbums }
            }
        }
    }

    func ensureJobTickerRunning() {
        guard jobTickerTask == nil else { return }
        let hasActiveWork = jobsState.hasRunningOrQueuedJobs || daemonBridge.hasRunningOrQueuedDaemonJobs
        guard jobsState.status.globalPolicy != .paused && hasActiveWork else { return }

        let libraryID = activeLibraryId
        let mode = dataSourceMode
        jobTickerTask = Task(priority: .utility) { [weak self] in
            var elapsedSinceMetadataRefresh = 0
            var jobsChangedSinceMetadataRefresh = false
            var previousJobProgress: [String: (status: JobStatus, processed: Int)] = Dictionary(
                (self?.jobsState.status.jobs ?? []).map { ($0.jobId, ($0.status, $0.processedItems)) },
                uniquingKeysWith: { _, latest in latest }
            )
            var previousCompletedJobIds: Set<String> = Set(
                (self?.jobsState.status.jobs ?? []).filter(\.isFinishedSuccessfully).map(\.jobId)
            )
            while !Task.isCancelled {
                let subscribedPush = mode == .unixSocketRPC && (self?.daemonBridge.isEventStreamSubscribed ?? false)
                let pollIntervalSeconds: Int = if subscribedPush {
                    (self?.selection == .backgroundTasks) ? 4 : 6
                } else {
                    (self?.selection != .backgroundTasks) ? 2 : 1
                }
                try? await Task.sleep(for: .seconds(pollIntervalSeconds))
                guard let self, !Task.isCancelled else { break }
                let active = self.jobsState.hasRunningOrQueuedJobs || self.daemonBridge.hasRunningOrQueuedDaemonJobs
                if self.activeLibraryId != libraryID || self.dataSourceMode != mode
                    || self.jobsState.status.globalPolicy == .paused
                    || !active {
                    break
                }
                if mode == .unixSocketRPC {
                    // The Rust scheduler advances independently. Never tick the local prototype here.
                    elapsedSinceMetadataRefresh += pollIntervalSeconds
                    let quickScanWasActive = self.jobsState.status.jobs.contains {
                        $0.jobType == "quick_scan" && ($0.status == .running || $0.status == .queued)
                    }
                    await self.refreshJobs()
                    guard !Task.isCancelled, self.activeLibraryId == libraryID, self.dataSourceMode == mode else { break }
                    let currentJobs = self.jobsState.status.jobs
                    let nowProgress: [String: (status: JobStatus, processed: Int)] = Dictionary(
                        currentJobs.map { ($0.jobId, (status: $0.status, processed: $0.processedItems)) },
                        uniquingKeysWith: { _, latest in latest }
                    )
                    if nowProgress.count != previousJobProgress.count || nowProgress.contains(where: { key, value in
                        guard let prev = previousJobProgress[key] else { return true }
                        return prev.status != value.status || prev.processed != value.processed
                    }) {
                        jobsChangedSinceMetadataRefresh = true
                        previousJobProgress = nowProgress
                    }
                    let nowCompleted = Set(currentJobs.filter(\.isFinishedSuccessfully).map(\.jobId))
                    let anyNewlyCompleted = !nowCompleted.subtracting(previousCompletedJobIds).isEmpty
                    previousCompletedJobIds = nowCompleted
                    let stillActive = self.jobsState.hasRunningOrQueuedJobs || self.daemonBridge.hasRunningOrQueuedDaemonJobs
                    let shouldRefreshMetadata = anyNewlyCompleted || !stillActive
                        || (elapsedSinceMetadataRefresh >= 6 && jobsChangedSinceMetadataRefresh)
                    if shouldRefreshMetadata {
                        elapsedSinceMetadataRefresh = 0
                        jobsChangedSinceMetadataRefresh = false
                        await self.refreshRPCRootsAndPeople()
                        if let albumsRes = try? await self.rpcBackend.albumsList(AlbumsListParams(libraryId: libraryID)) {
                            guard !Task.isCancelled, self.activeLibraryId == libraryID, self.dataSourceMode == mode else { break }
                            if self.smartAlbums != albumsRes.smartAlbums { self.smartAlbums = albumsRes.smartAlbums }
                            if self.userAlbums != albumsRes.userAlbums { self.userAlbums = albumsRes.userAlbums }
                        }
                        if (quickScanWasActive || anyNewlyCompleted),
                           self.selection == .allPhotos,
                           self.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                           self.gridItems.count < 500 {
                            await self.refreshAssets()
                        }
                    }
                    continue
                }
                let completedJobs = await self.localBackend.tickBackgroundJobs()
                await self.refreshJobs()
                guard !Task.isCancelled, self.activeLibraryId == libraryID, self.dataSourceMode == mode else { break }
                for job in completedJobs where job.isFinishedSuccessfully {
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
    func mergeDaemonJobsIntoLocalStatus(_ base: JobsStatusResult, daemonStatus: JobsStatusResult?) -> JobsStatusResult {
        guard dataSourceMode == .localFolder else { return base }
        var mergedJobs = base.jobs.filter { $0.jobType != "video_timeline" }
        guard let daemonStatus, let libId = daemonBridge.daemonLibraryId else {
            daemonBridge.daemonJobs = []
            return JobsStatusResult(
                globalPolicy: base.globalPolicy, overallProgress: base.overallProgress,
                activeSummary: base.activeSummary, resourceBudget: base.resourceBudget,
                modelsStatus: base.modelsStatus, jobs: mergedJobs
            )
        }

        daemonBridge.daemonJobs = daemonStatus.jobs
        if let modelsStatus = daemonStatus.modelsStatus {
            daemonBridge.daemonModelsStatus = modelsStatus
        }
        let daemonByType = DaemonJobAggregator.aggregateByType(daemonStatus.jobs)

        if let semJob = daemonByType["semantic_embed"] {
            let sigStatus = (daemonStatus.modelsStatus ?? daemonBridge.daemonModelsStatus)?.status(forKey: "siglip2")
            let sigInstalled = sigStatus?.installed ?? modelDownloads.isReady(.siglip2)
            let sigEnabled = sigStatus?.enabled ?? performancePrefs.enableSigLIP2Pack
            let realStatus: JobStatus = !semJob.isTerminalFailure && (!sigInstalled || !sigEnabled) && semJob.processedItems < semJob.totalItems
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
                if semJob.isTerminalFailure {
                    return "语义识别存在失败项（已处理 \(semJob.processedItems)/\(semJob.totalItems)）\(failSuffix)"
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
                let prev = jobsState.status.jobs.first { $0.jobType == "semantic_embed" }
                mergedJobs[idx] = mapped
                if let prev {
                    announceDaemonJobCompletionIfNeeded(jobKey: "semantic_embed:\(libId)", wasCompleted: prev.isFinishedSuccessfully, nowJob: mapped)
                }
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
                currentItemLabel: hashJob.isFinishedSuccessfully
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
                currentItemLabel: thumbJob.isFinishedSuccessfully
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

        if let videoJob = JobQueuePresentation.videoRow(from: daemonByType["video_timeline"]) {
            let previous = jobsState.status.jobs.first { $0.jobType == "video_timeline" }
            mergedJobs.insert(videoJob, at: min(3, mergedJobs.count))
            if let previous {
                announceDaemonJobCompletionIfNeeded(
                    jobKey: "video_timeline:\(libId)", wasCompleted: previous.isFinishedSuccessfully, nowJob: videoJob
                )
            }
        }

        let mergedBudget: ResourceBudget? = {
            let now = Date()
            let localSnap: SystemResourceMetrics.Snapshot
            if let cached = daemonBridge.lastResourceMetricsSnapshot,
               selection != .backgroundTasks,
               now.timeIntervalSince(daemonBridge.lastResourceMetricsAt) < 4.5 {
                localSnap = cached
            } else {
                let sampled = SystemResourceMetrics.sample()
                daemonBridge.lastResourceMetricsSnapshot = sampled
                daemonBridge.lastResourceMetricsAt = now
                localSnap = sampled
            }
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
            modelsStatus: daemonStatus.modelsStatus,
            jobs: mergedJobs
        )
    }

    private func announceDaemonJobCompletionIfNeeded(jobKey: String, wasCompleted: Bool, nowJob: BackgroundJob) {
        guard !wasCompleted, nowJob.isFinishedSuccessfully, nowJob.totalItems > 0 else { return }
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
        guard dataSourceMode != .goldenFixtures, !jobsState.statusUnavailable, !Task.isCancelled,
              jobsState.status.globalPolicy != .paused else { return }
        modelDownloads.refresh(modelDir: resolveDaemonModelDir())
        guard modelDownloads.inventory.siglip2Ready else {
            showToast("SigLIP2 语义模型未就绪，请先在「设置 → 本地模型」下载后再试", isError: true)
            return
        }

        let initial = jobScope
        if dataSourceMode == .localFolder,
           !rpcConnected || daemonBridge.daemonLibraryId == nil || (daemonBridge.daemonRoots.isEmpty && !watchRoots.isEmpty) {
            await syncLocalLibraryToDaemon(rootPaths: watchRoots.map(\.absPath))
        }
        guard !Task.isCancelled, initial.session == jobScope.session,
              initial.directory == activeLibraryDbDir, initial.source.library == activeLibraryId,
              initial.source.mode == dataSourceMode else { return }
        let scope = jobScope
        guard rpcConnected, let libId = effectiveDaemonLibraryId else {
            showToast("本地语义引擎未连接，请稍后重试", isError: true)
            return
        }

        do {
            let res = try await rpcBackend.jobsReanalyze(
                JobsReanalyzeParams(libraryId: libId, jobType: "semantic_embed", forceAll: forceAll)
            )
            guard !Task.isCancelled, scope == jobScope else { return }
            daemonBridge.announcedCompletedDaemonJobKeys.remove("semantic_embed:\(libId)")
            daemonBridge.announcedCompletedDaemonJobKeys.remove("video_timeline:\(libId)")
            daemonBridge.clearDaemonDetailCache()
            await refreshJobs()
            guard !Task.isCancelled, scope == jobScope else { return }
            ensureJobTickerRunning()
            if res.onlineTotal == 0 {
                showToast("当前引擎暂无在线媒体目录，请先在设置中链接目录", isError: true)
            } else if res.status == "paused" || jobsState.status.globalPolicy == .paused {
                showToast("语义识别已排队，恢复后台任务后继续")
            } else if forceAll {
                showSuccessToast("已重置语义向量，已排队重新识别（共 \(res.onlineTotal) 项）")
            } else {
                showSuccessToast("已重新排队补做缺失与失败的语义识别（共 \(res.onlineTotal) 项）")
            }
        } catch {
            guard !Task.isCancelled, scope == jobScope else { return }
            showToast("触发语义重识别失败：\(error.localizedDescription)", isError: true)
        }
    }
}
