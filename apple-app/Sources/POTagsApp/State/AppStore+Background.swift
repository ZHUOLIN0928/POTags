import Foundation
import SwiftUI
import POTagsCore

/// 后台任务队列调度、全库自动 Apple Vision OCR、真实人脸聚类与缩略图预热
@MainActor
public extension AppStore {
    func cancelBackgroundWorkers() {
        autoOCRTask?.cancel()
        autoOCRTask = nil
        faceDetectTask?.cancel()
        faceDetectTask = nil
        qualityDedupTask?.cancel()
        qualityDedupTask = nil
        thumbPrewarmTask?.cancel()
        thumbPrewarmTask = nil
        jobTickerTask?.cancel()
        jobTickerTask = nil
    }

    func ensureJobTickerRunning() {
        guard dataSourceMode != .unixSocketRPC else { return }
        guard jobTickerTask == nil else { return }
        let hasActiveWork = jobsState.hasRunningOrQueuedJobs || daemonBridge.hasRunningOrQueuedDaemonJobs
        guard jobsState.status.globalPolicy != .paused && hasActiveWork else { return }

        jobTickerTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { break }
                let active = self.jobsState.hasRunningOrQueuedJobs || self.daemonBridge.hasRunningOrQueuedDaemonJobs
                if self.dataSourceMode == .unixSocketRPC
                    || self.jobsState.status.globalPolicy == .paused
                    || !active {
                    break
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
            self?.jobTickerTask = nil
        }
    }

    func setJobPolicy(_ policy: JobPolicy) async {
        do {
            _ = try await activeClient.jobsSetPolicy(
                JobsSetPolicyParams(libraryId: activeLibraryId, policy: policy)
            )
            if dataSourceMode == .localFolder {
                await syncJobPolicyToDaemon(policy)
            }
            await refreshJobs()
            if policy == .paused {
                jobTickerTask?.cancel()
                jobTickerTask = nil
            } else {
                ensureJobTickerRunning()
            }
            showToast("调度模式：\(policy.shortLabel)")
        } catch {
            showToast(error.localizedDescription, isError: true)
        }
    }

    func toggleJobPause(jobId: String) async {
        if dataSourceMode == .unixSocketRPC {
            _ = try? await rpcBackend.jobsTogglePause(JobIdParams(jobId: jobId))
            await refreshJobs()
            return
        }
        if jobId == "job-semantic" || jobId == "job-video-timeline" || jobId == "job-thumbnail-gen" {
            let job = jobsState.status.jobs.first(where: { $0.jobId == jobId })
            let nextPolicy: JobPolicy
            if job?.status == .paused {
                nextPolicy = .immediate
            } else if job?.schedulePolicy == .idleOnly {
                nextPolicy = .immediate
            } else {
                nextPolicy = .paused
            }
            await setJobPolicy(nextPolicy)
            return
        }
        await localBackend.toggleJobPause(jobId: jobId)
        await refreshJobs()
        ensureJobTickerRunning()
    }

    func retryJob(jobId: String) async {
        if dataSourceMode == .unixSocketRPC {
            _ = try? await rpcBackend.jobsRetry(JobIdParams(jobId: jobId))
            await refreshJobs()
            return
        }
        await localBackend.retryJob(jobId: jobId)
        await refreshJobs()
        ensureJobTickerRunning()
    }

    func refreshJobs() async {
        do {
            let baseStatus = try await activeClient.jobsStatus(JobsStatusParams(libraryId: activeLibraryId))
            let status = await mergeDaemonJobsIntoLocalStatus(baseStatus)
            let running = status.jobs.first(where: { $0.status == .running })
            let queued = status.jobs.first(where: { $0.status == .queued })
            let paused = status.jobs.first(where: { $0.status == .paused })
            let failed = status.jobs.first(where: { $0.status == .failed })

            let summary: String
            let progress: Double
            if let running {
                summary = "\(running.title) · \(running.processedItems)/\(running.totalItems)"
                progress = running.progress
            } else if let queued, status.globalPolicy != .paused {
                summary = "排队中 · \(queued.title)"
                progress = queued.progress
            } else if status.globalPolicy == .paused, let paused {
                summary = "已暂停 · \(paused.title)"
                progress = paused.progress
            } else if let failed {
                summary = "需重试 · \(failed.title)"
                progress = failed.progress
            } else if let paused {
                summary = "已暂停 · \(paused.title)"
                progress = paused.progress
            } else {
                summary = "已就绪"
                progress = 1.0
            }

            jobsState.status = JobsStatusResult(
                globalPolicy: status.globalPolicy,
                overallProgress: progress,
                activeSummary: summary,
                resourceBudget: status.resourceBudget,
                jobs: status.jobs
            )
        } catch {
            // Preserve last known status
        }
        if dataSourceMode != .unixSocketRPC {
            jobsState.logs = await localBackend.recentLogs()
        }
    }

    /// 温和预热首屏及邻近 240 项网格缩略图（避免上万张外置盘图库启动时全量预热占满内存与磁盘 I/O）
    func startBackgroundThumbnailPrewarm() {
        thumbPrewarmTask?.cancel()
        let items = cachedAllAssets.prefix(240).compactMap { asset -> (String, MediaKind)? in
            guard let path = allFilePathMap[asset.assetId] else { return nil }
            return (path, asset.mediaKind)
        }
        guard !items.isEmpty else { return }
        let bucket = thumbnailBucketPixelSize

        thumbPrewarmTask = Task(priority: .utility) { [weak self] in
            for chunkStart in stride(from: 0, to: items.count, by: 12) {
                guard let self, !Task.isCancelled else { break }
                while self.isLightboxOpen {
                    if Task.isCancelled { return }
                    try? await Task.sleep(for: .milliseconds(350))
                }
                let chunkEnd = min(items.count, chunkStart + 12)
                await withTaskGroup(of: Void.self) { group in
                    for idx in chunkStart..<chunkEnd {
                        let (path, kind) = items[idx]
                        if ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: bucket) != nil {
                            continue
                        }
                        group.addTask(priority: .background) {
                            _ = await ThumbnailCache.shared.thumbnail(
                                for: path,
                                mediaKind: kind,
                                maxPixelSize: bucket,
                                priority: .prefetch
                            )
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(45))
            }
        }
    }

    /// 偏好联动：闲时整理总开关
    func syncIdleAnalysisPreference() async {
        let enabled = preferences.enableIdleAnalysis
        await setJobPolicy(enabled ? .auto : .paused)
        if enabled {
            if preferences.enableAutoOCR && autoOCRTask == nil {
                startBackgroundAutoOCR()
            }
            if preferences.enableFaceRecognition && faceDetectTask == nil && people.isEmpty {
                startBackgroundFaceDetection()
            }
            if preferences.enableQualityAndDedup && qualityDedupTask == nil {
                startBackgroundQualityAndDedup()
            }
        } else {
            autoOCRTask?.cancel()
            autoOCRTask = nil
            qualityDedupTask?.cancel()
            qualityDedupTask = nil
        }
    }

    /// 偏好联动：自动文字识别开关
    func syncAutoOCRPreference() {
        if preferences.enableAutoOCR {
            if dataSourceMode == .localFolder && !cachedAllAssets.isEmpty {
                startBackgroundAutoOCR()
            }
        } else {
            autoOCRTask?.cancel()
            autoOCRTask = nil
        }
    }

    /// 偏好联动：人物识别开关
    func syncFaceRecognitionPreference() {
        if preferences.enableFaceRecognition {
            if dataSourceMode == .localFolder && !cachedAllAssets.isEmpty && people.isEmpty {
                startBackgroundFaceDetection()
            }
        } else {
            faceDetectTask?.cancel()
            faceDetectTask = nil
            isFaceDetectionRunning = false
        }
    }

    func rerunAllAutoOCR() {
        guard dataSourceMode == .localFolder, !cachedAllAssets.isEmpty else { return }
        jobsState.ocrCheckedEmptyAssetIds.removeAll()
        startBackgroundAutoOCR(forceAll: true)
        showToast("已开始重新识别图中文字")
    }

    func showSuccessToast(_ message: String) {
        toastState.showSuccess(message)
    }

    func rerunFaceRecognition() {
        guard dataSourceMode == .localFolder, !cachedAllAssets.isEmpty else { return }
        startBackgroundFaceDetection(forceAll: true)
        showToast("已开始重新扫描人物")
    }

    /// 全库主动自动 OCR（优先命中外置盘持久化缓存，零重复推理；大图交互期间主动暂停让路）
    func startBackgroundAutoOCR(forceAll: Bool = false) {
        autoOCRTask?.cancel()
        guard preferences.enableAutoOCR else { return }
        let batch = cachedAllAssets.filter {
            $0.mediaKind != .video && (forceAll || !$0.hasOCRText) && allFilePathMap[$0.assetId] != nil
        }
        guard !batch.isEmpty else { return }

        autoOCRTask = Task(priority: .background) { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.analysisCache.configure(directoryPath: self.activeLibraryDbDir)
            if forceAll { await self.analysisCache.clearOCR() }

            let total = batch.count
            let paths = batch.compactMap { self.allFilePathMap[$0.assetId] }
            let fileKeysByPath = await self.analysisCache.batchResolveFileKeys(for: paths)
            guard !Task.isCancelled else { return }

            let cachedOCRByKey: [String: CachedOCREntry] = forceAll
                ? [:]
                : await self.analysisCache.batchOCREntries(for: Array(fileKeysByPath.values))
            guard !Task.isCancelled else { return }

            var batchRestoreEntries: [(assetId: String, lines: [String], confidence: Double, fullText: String)] = []
            var uncachedAssets: [(asset: AssetSummary, path: String, fileKey: String)] = []
            uncachedAssets.reserveCapacity(total)
            var emptyHitIds: [String] = []

            for asset in batch {
                guard let path = self.allFilePathMap[asset.assetId] else { continue }
                let fileKey = fileKeysByPath[path] ?? path
                if let cached = cachedOCRByKey[fileKey] {
                    if cached.hasText {
                        self.searchHighlightState.cacheOCRBlocks(cached.blocks, for: asset.assetId)
                        batchRestoreEntries.append((asset.assetId, cached.lines, cached.averageConfidence, cached.fullText))
                    } else {
                        emptyHitIds.append(asset.assetId)
                    }
                } else {
                    uncachedAssets.append((asset, path, fileKey))
                }
            }

            if !emptyHitIds.isEmpty {
                self.jobsState.ocrCheckedEmptyAssetIds.formUnion(emptyHitIds)
            }
            var totalRecognized = batchRestoreEntries.count
            if !batchRestoreEntries.isEmpty {
                let restoredSignals = await self.localBackend.applyBatchOCRSignals(batchRestoreEntries)
                for (aid, sig) in restoredSignals {
                    self.patchLocalOCRSignal(assetId: aid, signal: sig)
                }
                await self.applyLocalDocumentClassification(
                    forOCREntries: batchRestoreEntries.map { ($0.assetId, $0.fullText) }
                )
            }

            if uncachedAssets.isEmpty {
                let doneLabel = "已从缓存恢复（\(totalRecognized) 张含文字）"
                await self.localBackend.updateRealOCRJob(processed: total, total: total, currentLabel: doneLabel, completed: true)
                await self.refreshJobs()
                if totalRecognized > 0 { await self.refreshSmartAlbumsAndPeopleLight() }
                await self.runBackgroundQRCodeScan(batch: batch, fileKeysByPath: fileKeysByPath)
                return
            }

            var recognizedDelta = batchRestoreEntries.count
            var computedNew = 0
            var startedJob = false
            let cachedCount = total - uncachedAssets.count
            var lastFlushAt = Date()
            var lastUIRefreshAt = Date.distantPast
            var cursor = 0

            while cursor < uncachedAssets.count {
                if Task.isCancelled { break }
                while self.isLightboxOpen
                    || !self.preferences.enableAutoOCR
                    || self.jobsState.status.globalPolicy == .paused
                    || self.jobsState.status.jobs.first(where: { $0.jobId == "job-ocr" })?.status == .paused {
                    if Task.isCancelled { await self.analysisCache.flush(); return }
                    try? await Task.sleep(for: .milliseconds(400))
                }
                let tuning = self.localWorkerTuning()
                let sliceEnd = min(uncachedAssets.count, cursor + tuning.concurrency)
                let slice = Array(uncachedAssets[cursor..<sliceEnd])
                let processedSoFar = cachedCount + cursor

                if !startedJob, let first = slice.first {
                    startedJob = true
                    await self.localBackend.updateRealOCRJob(processed: processedSoFar, total: total, currentLabel: first.asset.primaryFilename, completed: false)
                    await self.refreshJobs()
                    lastUIRefreshAt = Date()
                }

                let ocrSvc = self.ocrService
                let prio = tuning.priority
                let sliceResults: [(asset: AssetSummary, fileKey: String, result: VisionOCRResult?)] = await withTaskGroup(
                    of: (AssetSummary, String, VisionOCRResult?).self
                ) { group in
                    for item in slice {
                        group.addTask(priority: prio) {
                            let res = try? await ocrSvc.recognizeText(atFilePath: item.path, priority: prio, fastMode: true)
                            return (item.asset, item.fileKey, res)
                        }
                    }
                    var out: [(AssetSummary, String, VisionOCRResult?)] = []
                    out.reserveCapacity(slice.count)
                    for await r in group { out.append(r) }
                    return out
                }

                for (asset, fileKey, res) in sliceResults {
                    if let result = res, !result.lines.isEmpty {
                        await self.analysisCache.setOCREntry(CachedOCREntry(result: result), for: fileKey)
                        await self.applyLocalOCRResult(
                            assetId: asset.assetId,
                            lines: result.lines,
                            blocks: result.blocks,
                            confidence: result.averageConfidence,
                            fullText: result.fullText
                        )
                        recognizedDelta += 1
                        totalRecognized += 1
                    } else {
                        await self.analysisCache.setOCREntry(.empty, for: fileKey)
                        self.jobsState.ocrCheckedEmptyAssetIds.insert(asset.assetId)
                    }
                }
                cursor = sliceEnd
                computedNew += slice.count

                let now = Date()
                if now.timeIntervalSince(lastFlushAt) >= 3.0 {
                    await self.analysisCache.flush()
                    lastFlushAt = now
                }
                let doneNow = cachedCount + cursor
                if doneNow == total || now.timeIntervalSince(lastUIRefreshAt) >= 1.2 {
                    let lastName = slice.last?.asset.primaryFilename ?? ""
                    await self.localBackend.updateRealOCRJob(
                        processed: doneNow,
                        total: total,
                        currentLabel: doneNow == total ? "已完成" : lastName,
                        completed: doneNow == total
                    )
                    await self.refreshJobs()
                    lastUIRefreshAt = now
                    if recognizedDelta > 0 {
                        recognizedDelta = 0
                        await self.refreshSmartAlbumsAndPeopleLight()
                    }
                    if doneNow == total {
                        self.showSuccessToast(totalRecognized > 0 ? "文字识别已完成 · 发现 \(totalRecognized) 张含文字照片" : "文字识别已完成")
                    }
                }
                if tuning.sleepMs > 0 {
                    try? await Task.sleep(for: .milliseconds(Int(tuning.sleepMs)))
                }
            }
            await self.analysisCache.flush()
            await self.runBackgroundQRCodeScan(batch: batch, fileKeysByPath: fileKeysByPath)
        }
    }

    private func applyLocalOCRResult(
        assetId: String,
        lines: [String],
        blocks: [VisionTextBlock],
        confidence: Double,
        fullText: String
    ) async {
        let sigRes = try? await localBackend.assetsUpsertSignal(
            AssetsUpsertSignalParams(
                assetId: assetId,
                signalType: "ocr_text",
                extractorName: "apple_vision_ocr",
                extractorVersion: "macOS27",
                confidence: confidence,
                textSummary: fullText,
                payloadJson: .object(["lines": .array(lines.map { .string($0) })])
            )
        )
        searchHighlightState.cacheOCRBlocks(blocks, for: assetId)
        let newSig = AssetSignal(
            signalId: sigRes?.signalId,
            signalType: "ocr_text",
            extractorName: "apple_vision_ocr",
            extractorVersion: "macOS27",
            confidence: confidence,
            textSummary: fullText,
            payloadJson: .object(["lines": .array(lines.map { .string($0) })])
        )
        patchLocalOCRSignal(assetId: assetId, signal: newSig)
        await applyLocalDocumentClassification(forOCREntries: [(assetId, fullText)])
    }

    /// 轻量更新侧边栏智能相簿计数与人物列表（不重复拷贝全库 684+ 资产快照，绝不抢占主线程导致界面卡顿）
    func refreshSmartAlbumsAndPeopleLight() async {
        if let result = try? await activeClient.albumsList(AlbumsListParams(libraryId: activeLibraryId)) {
            if smartAlbums != result.smartAlbums { smartAlbums = result.smartAlbums }
        }
        if dataSourceMode != .unixSocketRPC {
            let newPeople = await localBackend.listPeople()
            let newHidden = await localBackend.hiddenPeopleCount()
            if people != newPeople { people = newPeople }
            if hiddenPeopleCount != newHidden { hiddenPeopleCount = newHidden }
        }
    }

    /// 检视器打开某张尚未识别文字的照片时，自动优先补跑单图 OCR（无需用户手动点按钮）
    func ensureAutoOCR(for asset: AssetSummary) async {
        guard preferences.enableAutoOCR else { return }
        guard asset.mediaKind != .video else { return }
        guard !asset.hasOCRText else { return }
        guard !jobsState.ocrCheckedEmptyAssetIds.contains(asset.assetId) else { return }
        guard jobsState.ocrRunningAssetId == nil else { return }
        await runAppleVisionOCR(for: asset, silentWhenEmpty: true)
    }

    func runAppleVisionOCR(for asset: AssetSummary, silentWhenEmpty: Bool = false) async {
        guard asset.mediaKind != .video else { return }
        guard jobsState.ocrRunningAssetId == nil else { return }
        jobsState.ocrRunningAssetId = asset.assetId
        defer { jobsState.ocrRunningAssetId = nil }

        do {
            if let filePath = await resolveLocalFilePath(for: asset.assetId) {
                let fileKey = LocalAnalysisCacheStore.fileKey(for: filePath)
                let result = try await ocrService.recognizeText(atFilePath: filePath, priority: .userInitiated, fastMode: false)
                guard !result.lines.isEmpty else {
                    await analysisCache.setOCREntry(.empty, for: fileKey)
                    await analysisCache.flush()
                    jobsState.ocrCheckedEmptyAssetIds.insert(asset.assetId)
                    if !silentWhenEmpty { showToast("未识别到文字") }
                    return
                }
                await analysisCache.setOCREntry(CachedOCREntry(result: result), for: fileKey)
                await analysisCache.flush()
                jobsState.ocrCheckedEmptyAssetIds.remove(asset.assetId)
                searchHighlightState.cacheOCRBlocks(result.blocks, for: asset.assetId)
                let sigRes = try await activeClient.assetsUpsertSignal(
                    AssetsUpsertSignalParams(
                        assetId: asset.assetId,
                        signalType: "ocr_text",
                        extractorName: "apple_vision_ocr",
                        extractorVersion: "macOS27",
                        confidence: result.averageConfidence,
                        textSummary: result.fullText,
                        payloadJson: .object(["lines": .array(result.lines.map { .string($0) })])
                    )
                )
                let newSig = AssetSignal(
                    signalId: sigRes.signalId,
                    signalType: "ocr_text",
                    extractorName: "apple_vision_ocr",
                    extractorVersion: "macOS27",
                    confidence: result.averageConfidence,
                    textSummary: result.fullText,
                    payloadJson: .object(["lines": .array(result.lines.map { .string($0) })])
                )
                patchLocalOCRSignal(assetId: asset.assetId, signal: newSig)
                triggerSelectedAssetDetailRefresh()
                await refreshAlbumsAndRoots()
                if !silentWhenEmpty { showToast("已识别 \(result.lines.count) 行文字") }
            } else if !silentWhenEmpty {
                showToast(asset.isOnline ? "当前示例图片无本地原件" : "原文件当前离线", isError: true)
            }
        } catch {
            if !silentWhenEmpty { showToast("文字识别失败", isError: true) }
        }
    }

    private func patchLocalOCRSignal(assetId: String, signal: AssetSignal) {
        if let idx = assetIndexById[assetId], idx < assets.count {
            var sigs = assets[idx].signals ?? []
            sigs.removeAll { $0.signalType == "ocr_text" }
            sigs.append(signal)
            assets[idx].signals = sigs
        }
        if let cIdx = cachedAllAssetIndexById[assetId], cIdx < cachedAllAssets.count {
            var sigs = cachedAllAssets[cIdx].signals ?? []
            sigs.removeAll { $0.signalType == "ocr_text" }
            sigs.append(signal)
            cachedAllAssets[cIdx].signals = sigs
        }
    }
}
