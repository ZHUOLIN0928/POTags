import Foundation

extension LocalInteractiveBackend {
    /// 渐进式流式扫盘批次注入：让客户端在首扫尚未结束时即刻进入图库边扫边看
    func ingestStreamingBatch(
        _ batch: [LocalMediaScanner.ScannedAsset],
        rootId: String,
        expectedLibraryId: String
    ) {
        guard expectedLibraryId == activeLibraryId, !batch.isEmpty else { return }
        guard !removedRootIds.contains(rootId) else { return }
        guard watchRoots.isEmpty || watchRoots.contains(where: { $0.rootId == rootId }) else { return }
        let added = registerScanned(batch, rootId: rootId)
        if !added.isEmpty {
            assetOrder.append(contentsOf: added)
        }
        if let idx = watchRoots.firstIndex(where: { $0.rootId == rootId }) {
            let count = assetRootById.values.reduce(0) { $0 + ($1 == rootId ? 1 : 0) }
            watchRoots[idx].assetCount = count
        }
    }

    /// 非阻塞流式挂载只读目录：立即登记目录行与 `quick_scan` 任务并在后台流式注入批次，绝不卡死设置界面。
    public func mountRootStreaming(
        _ params: LibraryMountRootParams,
        onBatchReady: (@Sendable () -> Void)? = nil,
        onComplete: (@Sendable (Int) -> Void)? = nil
    ) throws -> LibraryMountRootResult {
        guard params.libraryId == activeLibraryId || activeLibraryId.isEmpty else {
            throw POTagsBackendError.rpc(code: .libraryNotFound, rawCode: -32001, message: "未找到资源库 \(params.libraryId)")
        }
        let url = LocalScanIndex.canonical(URL(fileURLWithPath: params.absPath))
        let loading = activeLibraryId
        if let existing = watchRoots.first(where: { $0.absPath == url.path }) {
            onComplete?(existing.assetCount)
            return LibraryMountRootResult(rootId: existing.rootId, scanJobId: "job-quick-scan")
        }
        let rootId = "root-\(nextSeq())"
        let displayName = params.displayName ?? url.lastPathComponent
        let info = WatchRootInfo(
            rootId: rootId,
            originLibraryId: loading,
            displayName: displayName,
            absPath: url.path,
            isOnline: FileManager.default.fileExists(atPath: url.path),
            assetCount: 0,
            autoIngestNew: params.autoIngestNew ?? true
        )
        watchRoots.append(info)
        let scanJobId = "job-mount-\(nextSeq())"
        jobs.insert(
            BackgroundJob(
                jobId: scanJobId,
                jobType: "quick_scan",
                title: "新增挂载：\(displayName)",
                status: .running,
                schedulePolicy: .immediate,
                totalItems: 0,
                processedItems: 0,
                failedItems: 0,
                currentItemLabel: "正在扫描目录...",
                updatedAt: isoNow()
            ),
            at: 0
        )
        let dbDir = activeLibraryDbDir
        let localScanner = scanner
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            let scanned = await localScanner.scanDirectoryReadOnly(
                rootURL: url,
                rootId: rootId,
                libraryId: loading,
                indexDirectory: dbDir,
                onBatch: self.makeStreamingBatchHandler(
                    rootId: rootId,
                    expectedLibraryId: loading,
                    onBatchReady: onBatchReady
                )
            )
            guard !Task.isCancelled else { return }
            let completed = await self.finishStreamingMount(
                scanned: scanned,
                rootId: rootId,
                scanJobId: scanJobId,
                displayName: displayName,
                expectedLibraryId: loading
            )
            guard completed else { return }
            onBatchReady?()
            onComplete?(scanned.count)
        }
        activeMountTasks[rootId] = task
        return LibraryMountRootResult(rootId: rootId, scanJobId: scanJobId)
    }

    @discardableResult
    private func finishStreamingMount(
        scanned: [LocalMediaScanner.ScannedAsset],
        rootId: String,
        scanJobId: String,
        displayName: String,
        expectedLibraryId: String
    ) -> Bool {
        activeMountTasks.removeValue(forKey: rootId)
        guard expectedLibraryId == activeLibraryId,
              !removedRootIds.contains(rootId),
              let rootIdx = watchRoots.firstIndex(where: { $0.rootId == rootId }) else {
            jobs.removeAll { $0.jobId == scanJobId }
            return false
        }
        let added = registerScanned(scanned, rootId: rootId)
        if !added.isEmpty {
            assetOrder.insert(contentsOf: added, at: 0)
            pendingHashCursor = 0
        }
        let rootCount = assetRootById.values.reduce(0) { $0 + ($1 == rootId ? 1 : 0) }
        watchRoots[rootIdx].assetCount = rootCount
        rebuildPeopleClusters()
        if let jobIdx = jobs.firstIndex(where: { $0.jobId == scanJobId }) {
            jobs[jobIdx].status = .completed
            jobs[jobIdx].totalItems = max(rootCount, 1)
            jobs[jobIdx].processedItems = max(rootCount, 1)
            jobs[jobIdx].currentItemLabel = "已只读索引 \(rootCount) 项资产"
            jobs[jobIdx].updatedAt = isoNow()
        }
        appendLog("已挂载只读目录 \(displayName)（\(rootCount) 项）", jobId: scanJobId)
        return true
    }

    /// 移除只读目录时立刻终止仍在扫描的后台任务、清理搜索语料并在目录归零时清空全部本地任务队列。
    func finalizeWatchRootRemoval(rootId: String, removedIds: Set<String>) {
        removedRootIds.insert(rootId)
        activeMountTasks.removeValue(forKey: rootId)?.cancel()
        for id in removedIds {
            searchCorpusByAssetId.removeValue(forKey: id)
        }
        if watchRoots.isEmpty {
            let now = isoNow()
            jobs.removeAll { $0.jobId.hasPrefix("job-mount-") }
            for idx in jobs.indices {
                jobs[idx].status = .completed
                jobs[idx].totalItems = 0
                jobs[idx].processedItems = 0
                jobs[idx].failedItems = 0
                jobs[idx].currentItemLabel = "暂无已链接目录"
                jobs[idx].updatedAt = now
            }
            purgeStaleLocalCacheFiles()
        }
    }

    private func purgeStaleLocalCacheFiles() {
        let fm = FileManager.default
        let dbURL = URL(fileURLWithPath: activeLibraryDbDir)
        for name in [LocalAnalysisCacheStore.defaultCacheFileName, "local-scan-index-v1.json"] {
            let fileURL = dbURL.appendingPathComponent(name)
            if fm.fileExists(atPath: fileURL.path) {
                try? fm.removeItem(at: fileURL)
            }
        }
    }

    /// 清空本地内存图库全部目录、索引与任务状态（绝不删除硬盘原片）。
    public func clearAllIndex() {
        for root in watchRoots { removedRootIds.insert(root.rootId) }
        for (rid, task) in activeMountTasks {
            removedRootIds.insert(rid)
            task.cancel()
        }
        activeMountTasks.removeAll()
        let vaulted = vaultedAssetIds
        assetsById = assetsById.filter { vaulted.contains($0.key) }
        assetOrder = assetOrder.filter { vaulted.contains($0) }
        searchCorpusByAssetId = searchCorpusByAssetId.filter { vaulted.contains($0.key) }
        assetFileURLById = assetFileURLById.filter { vaulted.contains($0.key) }
        assetLiveVideoURLById = assetLiveVideoURLById.filter { vaulted.contains($0.key) }
        assetRootById.removeAll()
        watchRoots.removeAll()
        attachedLibraries.removeAll()
        people.removeAll()
        personNameOverrides.removeAll()
        hiddenPersonIds.removeAll()
        favoritePersonIds.removeAll()
        pendingHashCursor = 0
        for albumId in albumMembers.keys {
            albumMembers[albumId] = albumMembers[albumId]?.filter { vaulted.contains($0) } ?? []
        }
        syncUserAlbumCounts()
        taskLogs.removeAll()
        let now = isoNow()
        for idx in jobs.indices {
            jobs[idx].status = .completed
            jobs[idx].totalItems = 0
            jobs[idx].processedItems = 0
            jobs[idx].failedItems = 0
            jobs[idx].currentItemLabel = "索引已清空"
            jobs[idx].updatedAt = now
        }
        purgeStaleLocalCacheFiles()
        appendLog("已清空当前图库全部索引（硬盘原片未改动）")
    }

    nonisolated func makeStreamingBatchHandler(
        rootId: String,
        expectedLibraryId: String,
        onBatchReady: (@Sendable () -> Void)?
    ) -> (@Sendable ([LocalMediaScanner.ScannedAsset]) -> Void)? {
        guard let onBatchReady else { return nil }
        return { [weak self] batch in
            guard let self else { return }
            Task {
                await self.ingestStreamingBatch(batch, rootId: rootId, expectedLibraryId: expectedLibraryId)
                onBatchReady()
            }
        }
    }
}
