import Foundation
import SwiftUI
import POTagsCore

/// 本地画质与重复照片后台检测调度 + 本地 Rust `potagsd` 后台引擎按需自动拉起
@MainActor
public extension AppStore {
    private static let defaultDevModelDir: String = {
        if let env = ProcessInfo.processInfo.environment["POTAGS_MODEL_DIR"], !env.isEmpty {
            return env
        }
        return URL(fileURLWithPath: POTagsFormatters.defaultExtensionsDirectory(), isDirectory: true)
            .appendingPathComponent("models").path
    }()

    /// 根据当前调度策略与性能偏好实时计算本地后台工作线程并发度、QoS 优先级与节流间隔
    func localWorkerTuning() -> (concurrency: Int, priority: TaskPriority, sleepMs: UInt64) {
        let configured = max(1, min(8, performancePrefs.workerConcurrency))
        switch jobsState.status.globalPolicy {
        case .immediate:
            return (max(2, configured), .userInitiated, 0)
        case .auto:
            return (max(1, min(4, (configured + 1) / 2)), .utility, 15)
        case .idleOnly, .paused:
            return (1, .background, 25)
        }
    }

    // MARK: - Quality & Duplicate Detection Background Worker

    /// 偏好联动：画质评估与重复照片检测开关
    func syncQualityAndDedupPreference() {
        if preferences.enableQualityAndDedup {
            if dataSourceMode == .localFolder && !cachedAllAssets.isEmpty {
                startBackgroundQualityAndDedup()
            }
        } else {
            qualityDedupTask?.cancel()
            qualityDedupTask = nil
        }
    }

    /// 手动触发全库重跑画质与重复照片检测
    func rerunQualityAndDedup() {
        guard dataSourceMode == .localFolder, !cachedAllAssets.isEmpty else { return }
        startBackgroundQualityAndDedup(forceAll: true)
        showToast("已开始重新检测画质与重复照片")
    }

    /// 后台本地画质评估与重复照片检测（优先命中外置盘持久化哈希缓存，重启零重复解码）
    func startBackgroundQualityAndDedup(forceAll: Bool = false) {
        qualityDedupTask?.cancel()
        guard preferences.enableQualityAndDedup else { return }
        guard dataSourceMode != .unixSocketRPC else { return }

        let batch = cachedAllAssets.filter {
            $0.mediaKind != .video && allFilePathMap[$0.assetId] != nil
        }
        guard !batch.isEmpty else { return }

        qualityDedupTask = Task(priority: .background) { [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.analysisCache.configure(directoryPath: self.activeLibraryDbDir)
            if forceAll { await self.analysisCache.clearQuality() }

            let service = LocalQualityDedupService()
            let total = batch.count
            let paths = batch.compactMap { self.allFilePathMap[$0.assetId] }
            let fileKeysByPath = await self.analysisCache.batchResolveFileKeys(for: paths)
            guard !Task.isCancelled else { return }

            let pairs: [(assetId: String, fileKey: String)] = batch.compactMap { asset in
                guard let path = self.allFilePathMap[asset.assetId] else { return nil }
                return (asset.assetId, fileKeysByPath[path] ?? path)
            }
            let cachedByAssetId = forceAll ? [:] : await self.analysisCache.batchQualitySamples(for: pairs)
            guard !Task.isCancelled else { return }

            var samples: [LocalMediaQualitySample] = []
            samples.reserveCapacity(total)
            var uncached: [(asset: AssetSummary, path: String, fileKey: String)] = []
            for asset in batch {
                guard let path = self.allFilePathMap[asset.assetId] else { continue }
                if let hit = cachedByAssetId[asset.assetId] {
                    samples.append(hit)
                } else {
                    uncached.append((asset, path, fileKeysByPath[path] ?? path))
                }
            }

            var computedNew = 0
            var startedJob = false
            let cachedCount = total - uncached.count
            var lastFlushAt = Date()
            var lastUIRefreshAt = Date.distantPast
            var cursor = 0

            while cursor < uncached.count {
                if Task.isCancelled { break }
                if !self.preferences.enableQualityAndDedup
                    || self.jobsState.status.globalPolicy == .paused
                    || self.jobsState.status.jobs.first(where: { $0.jobId == "job-quality-dedup" })?.status == .paused {
                    await self.analysisCache.flush()
                    return
                }
                while self.isLightboxOpen {
                    if Task.isCancelled { await self.analysisCache.flush(); return }
                    try? await Task.sleep(for: .milliseconds(400))
                }
                let tuning = self.localWorkerTuning()
                let sliceEnd = min(uncached.count, cursor + tuning.concurrency)
                let slice = Array(uncached[cursor..<sliceEnd])
                let processedSoFar = cachedCount + cursor

                if !startedJob, let first = slice.first {
                    startedJob = true
                    await self.localBackend.updateQualityDedupJob(
                        processed: processedSoFar,
                        total: total,
                        currentLabel: first.asset.primaryFilename,
                        completed: false
                    )
                    await self.refreshJobs()
                    lastUIRefreshAt = Date()
                }

                let prio = tuning.priority
                let sliceResults: [(String, LocalMediaQualitySample?)] = await withTaskGroup(
                    of: (String, LocalMediaQualitySample?).self
                ) { group in
                    for item in slice {
                        group.addTask(priority: prio) {
                            let s = await service.analyzeImage(assetId: item.asset.assetId, filePath: item.path)
                            return (item.fileKey, s)
                        }
                    }
                    var out: [(String, LocalMediaQualitySample?)] = []
                    out.reserveCapacity(slice.count)
                    for await r in group { out.append(r) }
                    return out
                }

                for (fileKey, maybeSample) in sliceResults {
                    if let sample = maybeSample {
                        samples.append(sample)
                        await self.analysisCache.setQualitySample(sample, for: fileKey)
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
                if doneNow < total && now.timeIntervalSince(lastUIRefreshAt) >= 1.2 {
                    await self.localBackend.updateQualityDedupJob(
                        processed: doneNow,
                        total: total,
                        currentLabel: slice.last?.asset.primaryFilename ?? "",
                        completed: false
                    )
                    await self.refreshJobs()
                    lastUIRefreshAt = now
                }
                if tuning.sleepMs > 0 {
                    try? await Task.sleep(for: .milliseconds(Int(tuning.sleepMs)))
                }
            }

            await self.analysisCache.flush()
            guard !Task.isCancelled else { return }

            let collectedSamples = samples
            let signalsByAssetId = await Task.detached(priority: .utility) {
                LocalQualityDedupService.buildSignals(from: collectedSamples)
            }.value
            guard !Task.isCancelled else { return }

            var dupCount = 0
            var blurCount = 0
            for sigs in signalsByAssetId.values {
                if sigs.contains(where: {
                    $0.signalType == "phash" && $0.payloadJson?.objectValue?["is_duplicate"]?.boolValue == true
                }) {
                    dupCount += 1
                }
                if sigs.contains(where: {
                    $0.signalType == "quality_score" && $0.payloadJson?.objectValue?["is_blurry"]?.boolValue == true
                }) {
                    blurCount += 1
                }
            }

            await self.localBackend.applyQualityAndDedupSignals(signalsByAssetId)
            self.patchLocalQualityAndDedupSignals(signalsByAssetId)
            let doneLabel = computedNew == 0
                ? "已从缓存恢复 · \(dupCount) 张重复、\(blurCount) 张模糊"
                : "发现 \(dupCount) 张重复、\(blurCount) 张模糊"
            await self.localBackend.updateQualityDedupJob(
                processed: total,
                total: total,
                currentLabel: doneLabel,
                completed: true
            )
            await self.refreshSmartAlbumsAndPeopleLight()
            await self.refreshJobs()

            if case .album(let albumId) = self.selection,
               albumId == "smart-duplicates" || albumId == "smart-blurry" {
                await self.refreshAssets()
            }
            if self.showInspector {
                self.triggerSelectedAssetDetailRefresh()
            }

            if computedNew > 0 {
                self.showSuccessToast("画质与重复检测已完成 · 发现 \(dupCount) 张重复、\(blurCount) 张模糊")
            }
        }
    }

    private func patchLocalQualityAndDedupSignals(_ signalsByAssetId: [String: [AssetSignal]]) {
        guard !signalsByAssetId.isEmpty else { return }

        for (assetId, newSignals) in signalsByAssetId {
            if let idx = assetIndexById[assetId], idx < assets.count {
                var sigs = assets[idx].signals ?? []
                sigs.removeAll { $0.signalType == "quality_score" || $0.signalType == "phash" }
                sigs.append(contentsOf: newSignals)
                assets[idx].signals = sigs
            }
        }

        for idx in cachedAllAssets.indices {
            let aid = cachedAllAssets[idx].assetId
            guard let newSignals = signalsByAssetId[aid] else { continue }
            var sigs = cachedAllAssets[idx].signals ?? []
            sigs.removeAll { $0.signalType == "quality_score" || $0.signalType == "phash" }
            sigs.append(contentsOf: newSignals)
            cachedAllAssets[idx].signals = sigs
        }
    }

    // MARK: - Face Detection & Persistent FeaturePrint Cache

    /// 真实 Apple Vision 人脸检测与特征聚类（优先复用外置盘持久化特征，避免重复推理）
    func startBackgroundFaceDetection(forceAll: Bool = false) {
        faceDetectTask?.cancel()
        guard preferences.enableFaceRecognition, dataSourceMode != .unixSocketRPC else { return }
        let batch = cachedAllAssets.filter {
            $0.mediaKind != .video && allFilePathMap[$0.assetId] != nil
        }
        guard !batch.isEmpty else { return }

        isFaceDetectionRunning = true
        faceDetectTask = Task(priority: .background) { [weak self] in
            guard let self else { return }
            defer { self.isFaceDetectionRunning = false }
            // 当后端 potagsd + YuNet+SFace ONNX 模型就绪时，统一以真·人脸模型为唯一权威源，避免前端通用图像特征乱合并和双重算力消耗
            if !forceAll && self.shouldUseDaemonPeopleAuthority {
                let synced = await self.syncDaemonPeopleToWorkspace()
                if synced {
                    await self.localBackend.updateFaceDetectionJob(
                        processed: batch.count,
                        total: batch.count,
                        currentLabel: "已由 YuNet+SFace 引擎托管 · \(self.people.count) 位人物",
                        completed: true
                    )
                    await self.refreshJobs()
                    return
                }
            }
            await self.analysisCache.configure(directoryPath: self.activeLibraryDbDir)
            if forceAll { await self.analysisCache.clearFaces() }

            let total = batch.count
            let paths = batch.compactMap { self.allFilePathMap[$0.assetId] }
            let fileKeysByPath = await self.analysisCache.batchResolveFileKeys(for: paths)
            guard !Task.isCancelled else { return }

            let pairs: [(assetId: String, fileKey: String)] = batch.compactMap { asset in
                guard let path = self.allFilePathMap[asset.assetId] else { return nil }
                return (asset.assetId, fileKeysByPath[path] ?? path)
            }
            let cachedByAssetId = forceAll ? [:] : await self.analysisCache.batchFaceSamples(for: pairs)
            guard !Task.isCancelled else { return }

            var collected: [DetectedFaceSample] = []
            var uncached: [(asset: AssetSummary, path: String, fileKey: String)] = []
            for asset in batch {
                guard let path = self.allFilePathMap[asset.assetId] else { continue }
                if let cachedFaces = cachedByAssetId[asset.assetId] {
                    if !cachedFaces.isEmpty { collected.append(contentsOf: cachedFaces) }
                } else {
                    uncached.append((asset, path, fileKeysByPath[path] ?? path))
                }
            }

            var computedNew = 0
            var startedJob = false
            let cachedCount = total - uncached.count
            var lastFlushAt = Date()
            var lastClusterAt = Date.distantPast
            var cursor = 0

            while cursor < uncached.count {
                if Task.isCancelled { break }
                if !self.preferences.enableFaceRecognition
                    || self.jobsState.status.globalPolicy == .paused
                    || self.jobsState.status.jobs.contains(where: { ($0.jobId == "job-faces" || $0.jobType == "face_cluster") && $0.status == .paused }) {
                    await self.analysisCache.flush()
                    return
                }
                while self.isLightboxOpen {
                    if Task.isCancelled { await self.analysisCache.flush(); return }
                    try? await Task.sleep(for: .milliseconds(400))
                }
                let tuning = self.localWorkerTuning()
                let sliceEnd = min(uncached.count, cursor + tuning.concurrency)
                let slice = Array(uncached[cursor..<sliceEnd])
                let processedSoFar = cachedCount + cursor

                if !startedJob, let first = slice.first {
                    startedJob = true
                    await self.localBackend.updateFaceDetectionJob(processed: processedSoFar, total: total, currentLabel: first.asset.primaryFilename, completed: false)
                    await self.refreshJobs()
                    lastClusterAt = Date()
                }

                let fSvc = self.faceService
                let prio = tuning.priority
                let sliceResults: [(String, [DetectedFaceSample])] = await withTaskGroup(
                    of: (String, [DetectedFaceSample]).self
                ) { group in
                    for item in slice {
                        group.addTask(priority: prio) {
                            let s = await fSvc.detectFaces(assetId: item.asset.assetId, filePath: item.path)
                            return (item.fileKey, s)
                        }
                    }
                    var out: [(String, [DetectedFaceSample])] = []
                    out.reserveCapacity(slice.count)
                    for await r in group { out.append(r) }
                    return out
                }

                for (fileKey, samples) in sliceResults {
                    await self.analysisCache.setFaceSamples(samples, for: fileKey)
                    if !samples.isEmpty { collected.append(contentsOf: samples) }
                }
                cursor = sliceEnd
                computedNew += slice.count

                let now = Date()
                if now.timeIntervalSince(lastFlushAt) >= 3.0 {
                    await self.analysisCache.flush()
                    lastFlushAt = now
                }
                let doneNow = cachedCount + cursor
                if doneNow < total && now.timeIntervalSince(lastClusterAt) >= 2.5 {
                    self.cachedFaceSamples = collected
                    let clusters = VisionFaceService.clusterFaces(
                        collected,
                        distanceThreshold: Float(self.preferences.faceClusterThreshold),
                        learnedMergeLinks: self.learnedFaceMergeGroups,
                        rejectedAssetPairs: self.rejectedFaceAssetPairs
                    )
                    await self.localBackend.applyDetectedPeopleClusters(clusters)
                    await self.localBackend.updateFaceDetectionJob(processed: doneNow, total: total, currentLabel: slice.last?.asset.primaryFilename ?? "", completed: false)
                    await self.refreshSmartAlbumsAndPeopleLight()
                    await self.refreshJobs()
                    lastClusterAt = now
                }
                if tuning.sleepMs > 0 {
                    try? await Task.sleep(for: .milliseconds(Int(tuning.sleepMs)))
                }
            }

            await self.analysisCache.flush()
            guard !Task.isCancelled else { return }
            self.cachedFaceSamples = collected
            let clusters = VisionFaceService.clusterFaces(
                collected,
                distanceThreshold: Float(self.preferences.faceClusterThreshold),
                learnedMergeLinks: self.learnedFaceMergeGroups,
                rejectedAssetPairs: self.rejectedFaceAssetPairs
            )
            await self.localBackend.applyDetectedPeopleClusters(clusters)
            let doneLabel = computedNew == 0
                ? "已从缓存恢复 · \(clusters.count) 位人物"
                : "已识别 \(clusters.count) 位人物"
            await self.localBackend.updateFaceDetectionJob(processed: total, total: total, currentLabel: doneLabel, completed: true)
            await self.refreshSmartAlbumsAndPeopleLight()
            await self.refreshJobs()
            if computedNew > 0 {
                self.showSuccessToast(clusters.isEmpty ? "人脸检测已完成" : "人脸检测已完成 · 共识别 \(clusters.count) 位人物")
            }
        }
    }

    /// 调整相似度阈值或手动合并后，基于本地已提取的人脸特征原型即时重聚类（<20ms 无需重扫磁盘）
    func reclusterFacesWithCurrentThreshold() async {
        guard dataSourceMode != .unixSocketRPC, !cachedFaceSamples.isEmpty else { return }
        if shouldUseDaemonPeopleAuthority {
            _ = await syncDaemonPeopleToWorkspace()
            return
        }
        let clusters = VisionFaceService.clusterFaces(
            cachedFaceSamples,
            distanceThreshold: Float(preferences.faceClusterThreshold),
            learnedMergeLinks: learnedFaceMergeGroups,
            rejectedAssetPairs: rejectedFaceAssetPairs
        )
        await localBackend.applyDetectedPeopleClusters(clusters)
        await refreshSmartAlbumsAndPeopleLight()
    }

    // MARK: - Rust Daemon Lifecycle (Per-Library --db & Deterministic Socket)

    /// 绑定指定资源库目录启动/复用独立 `potagsd`（带单飞合并锁，彻底消除并发拉起产生孤儿进程的竞态）。
    @discardableResult
    func ensureBackendDaemonStarted(forDbDir targetDbDir: String? = nil, forceRestart: Bool = false) async -> Bool {
        if !forceRestart, let inFlight = daemonStartTask {
            return await inFlight.value
        }
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            return await self.performEnsureBackendDaemonStarted(forDbDir: targetDbDir, forceRestart: forceRestart)
        }
        daemonStartTask = task
        let ok = await task.value
        if daemonStartTask == task {
            daemonStartTask = nil
        }
        return ok
    }

    private func performEnsureBackendDaemonStarted(forDbDir targetDbDir: String? = nil, forceRestart: Bool = false) async -> Bool {
        let rawDir = targetDbDir ?? activeLibraryDbDir
        let stdDbDir = POTagsDaemonPaths.standardizeDirectory(rawDir)
        guard !stdDbDir.isEmpty else {
            rpcConnected = false
            let msg = "资源库目录无效，无法连接本地引擎"
            rpcPingStatusMessage = msg
            daemonBridge.lastDaemonError = msg
            return false
        }

        let expectedDbPath = POTagsDaemonPaths.databaseFilePath(forDbDir: stdDbDir)
        let socketPath = POTagsDaemonPaths.socketPath(forDbDir: stdDbDir)
        let logPath = POTagsDaemonPaths.logFilePath(forDbDir: stdDbDir)
        rpcSocketPath = socketPath
        daemonBridge.daemonSocketPath = socketPath
        daemonBridge.daemonLogPath = logPath

        let probeClient = UnixSocketRPCBackend(socketPath: socketPath, timeoutSeconds: 1.5)

        if !forceRestart,
           daemonProcess.boundDbDir == nil || daemonProcess.boundDbDir == stdDbDir,
           let ping = try? await probeClient.systemPing(),
           isPingMatchingDatabase(ping: ping, expectedDbPath: expectedDbPath),
           FileManager.default.fileExists(atPath: expectedDbPath) {
            replaceRPCBackend(socketPath: socketPath)
            rpcConnected = true
            daemonBridge.daemonDbPath = ping.dbPath ?? expectedDbPath
            daemonBridge.daemonModelsStatus = ping.modelsStatus
            daemonBridge.coremlCircuitTrips = ping.coremlCircuitTrips ?? 0
            daemonBridge.lastDaemonError = nil
            rpcPingStatusMessage = "已连接 · v\(ping.engineVersion)"
            await subscribeToDaemonEvents()
            await syncPerformanceConfigToDaemon()
            return true
        }

        // 若切库或旧进程指向的 DB 已失效，先异步优雅终止旧 `potagsd` 子进程（绝不阻塞 @MainActor）
        if forceRestart || (daemonProcess.boundDbDir != nil && daemonProcess.boundDbDir != stdDbDir) {
            await daemonProcess.terminateManagedDaemonAsync()
        }

        let modelDir = resolveDaemonModelDir()
        let perf = performancePrefs
        let perfEnv: [String: String] = [
            "POTAGS_MAX_MEMORY_MB": "\(perf.maxMemoryBudgetMB)",
            "POTAGS_WORKER_CONCURRENCY": "\(perf.workerConcurrency)",
            "POTAGS_IDLE_THRESHOLD_SECS": "\(perf.idleThresholdSeconds)",
            "POTAGS_IDLE_REQUIRE_AC": perf.idleRequireACPower ? "1" : "0",
            "POTAGS_IDLE_MAX_CPU_PCT": "\(perf.idleMaxCPUPercent)",
            "POTAGS_MODEL_TTL_SECS": "\(perf.modelUnloadTTLSeconds)",
            "POTAGS_ENABLE_YOLOX": perf.enableYOLOXPack ? "1" : "0",
            "POTAGS_ENABLE_FACES": perf.enableFacesONNXPack ? "1" : "0",
            "POTAGS_ENABLE_SIGLIP2": perf.enableSigLIP2Pack ? "1" : "0",
            "POTAGS_ENABLE_NSFW": perf.enableNSFWPack ? "1" : "0"
        ]
        switch await daemonProcess.launchDaemonAsync(dbDir: stdDbDir, modelDir: modelDir, extraEnv: perfEnv) {
        case .failure(let error):
            rpcConnected = false
            let msg = error.localizedDescription
            rpcPingStatusMessage = msg
            daemonBridge.lastDaemonError = msg
            return false
        case .success(let launched):
            daemonBridge.daemonSocketPath = launched.socketPath
            daemonBridge.daemonLogPath = launched.logPath
        }

        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(200))
            if Task.isCancelled { return false }
            if !daemonProcess.isManagedProcessRunning {
                break
            }
            if let ping = try? await probeClient.systemPing(),
               isPingMatchingDatabase(ping: ping, expectedDbPath: expectedDbPath) {
                replaceRPCBackend(socketPath: socketPath)
                rpcConnected = true
                daemonBridge.daemonDbPath = ping.dbPath ?? expectedDbPath
                daemonBridge.daemonModelsStatus = ping.modelsStatus
                daemonBridge.coremlCircuitTrips = ping.coremlCircuitTrips ?? 0
                daemonBridge.lastDaemonError = nil
                rpcPingStatusMessage = "已连接 · v\(ping.engineVersion)"
                await subscribeToDaemonEvents()
                await syncPerformanceConfigToDaemon()
                return true
            }
        }

        rpcConnected = false
        let logTail = LibraryDirectoryInspector.readLogTail(forDbDir: stdDbDir, maxBytes: 1200)
            .split(whereSeparator: \.isNewline)
            .suffix(4)
            .joined(separator: "\n")
        let errText = logTail.isEmpty
            ? "potagsd 未能在预期时间内响应，请点击查看日志排查"
            : "potagsd 启动失败：\(logTail)"
        rpcPingStatusMessage = "本地服务启动失败"
        daemonBridge.lastDaemonError = errText
        return false
    }

    private func isPingMatchingDatabase(ping: SystemPingResult, expectedDbPath: String) -> Bool {
        guard let reported = ping.dbPath, !reported.isEmpty else {
            return true
        }
        return POTagsDaemonPaths.standardizeFile(reported) == POTagsDaemonPaths.standardizeFile(expectedDbPath)
    }
}
