import Foundation

extension LocalInteractiveBackend {
    // MARK: - People & Vision Job Mutations

    @discardableResult
    public func togglePersonFavorite(personId: String) -> Bool {
        guard let idx = people.firstIndex(where: { $0.personId == personId }) else { return false }
        let nowFav = !favoritePersonIds.contains(personId)
        if nowFav { favoritePersonIds.insert(personId) } else { favoritePersonIds.remove(personId) }
        people[idx].isFavorite = nowFav
        appendLog(nowFav ? "已收藏人物「\(people[idx].name)」" : "已取消收藏人物「\(people[idx].name)」")
        return nowFav
    }

    public func hidePerson(personId: String) {
        guard people.contains(where: { $0.personId == personId }) else { return }
        hiddenPersonIds.insert(personId)
        appendLog("已隐藏人物")
    }

    public func unhideAllPeople() {
        hiddenPersonIds.removeAll()
        appendLog("已恢复全部隐藏人物")
    }

    public func applyDetectedPeopleClusters(_ detected: [PersonCluster]) {
        // 先统一清理旧 `apple_vision_face` 信号，防止合照中循环逐人写入时后者覆盖前者
        for aid in assetOrder {
            guard var asset = assetsById[aid], let existing = asset.signals,
                  existing.contains(where: { $0.extractorName == "apple_vision_face" }) else { continue }
            asset.signals = existing.filter { $0.extractorName != "apple_vision_face" }
            assetsById[aid] = asset
            searchCorpusByAssetId.removeValue(forKey: aid)
        }

        var updatedPeople: [PersonCluster] = []
        updatedPeople.reserveCapacity(detected.count)
        var visionNamesByAssetId: [String: [String]] = [:]

        for var cluster in detected {
            if let override = personNameOverrides[cluster.personId] {
                cluster.name = override
            }
            cluster.isFavorite = favoritePersonIds.contains(cluster.personId)
            updatedPeople.append(cluster)
            for aid in cluster.assetIds {
                var list = visionNamesByAssetId[aid] ?? []
                if !list.contains(cluster.name) {
                    list.append(cluster.name)
                    visionNamesByAssetId[aid] = list
                }
            }
        }

        for (aid, visionNames) in visionNamesByAssetId {
            guard var asset = assetsById[aid], !visionNames.isEmpty else { continue }
            var sigs = asset.signals ?? []
            var mergedNames = sigs
                .filter { $0.signalType == "person_tag" }
                .flatMap { $0.payloadJson?.objectValue?["names"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
            for name in visionNames where !mergedNames.contains(name) {
                mergedNames.append(name)
            }
            sigs.append(
                AssetSignal(
                    signalId: "vision-face-\(aid)",
                    signalType: "person_tag",
                    extractorName: "apple_vision_face",
                    extractorVersion: "macOS27",
                    confidence: 0.94,
                    textSummary: mergedNames.joined(separator: "、"),
                    payloadJson: .object(["names": .array(mergedNames.map { .string($0) })])
                )
            )
            asset.signals = sigs
            assetsById[aid] = asset
            searchCorpusByAssetId.removeValue(forKey: aid)
        }

        people = updatedPeople
        appendLog("Apple Vision 人脸检测完成：共识别 \(updatedPeople.count) 位真实人物", jobId: "job-faces")
    }

    public func updateFaceDetectionJob(processed: Int, total: Int, currentLabel: String, completed: Bool) {
        let nowISO = isoNow()
        if let idx = jobs.firstIndex(where: { $0.jobId == "job-faces" }) {
            jobs[idx].totalItems = max(1, total)
            jobs[idx].processedItems = min(total, processed)
            jobs[idx].status = completed ? .completed : .running
            jobs[idx].currentItemLabel = currentLabel
            jobs[idx].updatedAt = nowISO
        } else {
            jobs.insert(
                BackgroundJob(
                    jobId: "job-faces",
                    jobType: "face_cluster",
                    title: "人脸检测与聚类",
                    status: completed ? .completed : .running,
                    schedulePolicy: .idleOnly,
                    totalItems: max(1, total),
                    processedItems: min(total, processed),
                    failedItems: 0,
                    currentItemLabel: currentLabel,
                    updatedAt: nowISO
                ),
                at: 0
            )
        }
    }

    @discardableResult
    public func renamePerson(personId: String, newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = people.firstIndex(where: { $0.personId == personId }) else { return false }
        let oldName = people[idx].name
        guard oldName != trimmed else { return false }

        // If another person already has the exact same name, merge seamlessly into that person!
        if let existingIdx = people.firstIndex(where: { $0.personId != personId && $0.name == trimmed }) {
            let targetId = people[existingIdx].personId
            mergePeople(sourcePersonId: personId, targetPersonId: targetId)
            return true
        }

        people[idx].name = trimmed
        personNameOverrides[personId] = trimmed
        replacePersonTagName(in: people[idx].assetIds, from: oldName, to: trimmed)
        appendLog("已重命名人物：「\(oldName)」→「\(trimmed)」")
        return false
    }

    public func mergePeople(sourcePersonId: String, targetPersonId: String) {
        guard sourcePersonId != targetPersonId,
              let srcIdx = people.firstIndex(where: { $0.personId == sourcePersonId }),
              let dstIdx = people.firstIndex(where: { $0.personId == targetPersonId }) else { return }

        let source = people[srcIdx]
        let targetName = people[dstIdx].name
        var mergedIds = people[dstIdx].assetIds
        var existing = Set(mergedIds)
        for aid in source.assetIds where !existing.contains(aid) {
            existing.insert(aid)
            mergedIds.append(aid)
        }
        people[dstIdx].assetIds = mergedIds
        for (aid, rect) in source.faceRectsByAssetId where people[dstIdx].faceRectsByAssetId[aid] == nil {
            people[dstIdx].faceRectsByAssetId[aid] = rect
        }
        if favoritePersonIds.contains(sourcePersonId) {
            favoritePersonIds.remove(sourcePersonId)
            favoritePersonIds.insert(targetPersonId)
            people[dstIdx].isFavorite = true
        }
        personNameOverrides[sourcePersonId] = targetName
        replacePersonTagName(in: source.assetIds, from: source.name, to: targetName)
        people.removeAll { $0.personId == sourcePersonId }
        appendLog("已合并人物：「\(source.name)」→「\(targetName)」")
    }

    private func replacePersonTagName(in assetIds: [String], from oldName: String, to newName: String) {
        for assetId in assetIds {
            guard var asset = assetsById[assetId], var sigs = asset.signals else { continue }
            var changed = false
            for sIdx in sigs.indices where sigs[sIdx].signalType == "person_tag" {
                if let names = sigs[sIdx].payloadJson?.objectValue?["names"]?.arrayValue?.compactMap(\.stringValue) {
                    var seen = Set<String>()
                    let updated = names.map { $0 == oldName ? newName : $0 }.filter { seen.insert($0).inserted }
                    if updated != names {
                        sigs[sIdx] = AssetSignal(
                            signalId: sigs[sIdx].signalId,
                            signalType: sigs[sIdx].signalType,
                            extractorName: sigs[sIdx].extractorName,
                            extractorVersion: sigs[sIdx].extractorVersion,
                            confidence: sigs[sIdx].confidence,
                            textSummary: updated.joined(separator: "、"),
                            payloadJson: .object(["names": .array(updated.map { .string($0) })])
                        )
                        changed = true
                    }
                }
            }
            if changed {
                asset.signals = sigs
                assetsById[assetId] = asset
                searchCorpusByAssetId.removeValue(forKey: assetId)
            }
        }
    }

    public func updateRealOCRJob(processed: Int, total: Int, currentLabel: String, completed: Bool) {
        let nowISO = isoNow()
        if let idx = jobs.firstIndex(where: { $0.jobId == "job-ocr" }) {
            jobs[idx].totalItems = max(1, total)
            jobs[idx].processedItems = min(total, processed)
            jobs[idx].status = completed ? .completed : .running
            jobs[idx].currentItemLabel = currentLabel
            jobs[idx].updatedAt = nowISO
        } else {
            jobs.insert(
                BackgroundJob(
                    jobId: "job-ocr",
                    jobType: "ocr_extract",
                    title: "图中文字识别",
                    status: completed ? .completed : .running,
                    schedulePolicy: .idleOnly,
                    totalItems: max(1, total),
                    processedItems: min(total, processed),
                    failedItems: 0,
                    currentItemLabel: currentLabel,
                    updatedAt: nowISO
                ),
                at: 0
            )
        }
    }

    // MARK: - Watch Roots, Albums, Assets & Job Queue Mutations

    public func toggleRootOnline(rootId: String) {
        guard let idx = watchRoots.firstIndex(where: { $0.rootId == rootId }) else { return }
        watchRoots[idx].isOnline.toggle()
        let isNowOnline = watchRoots[idx].isOnline
        for (aid, mappedRoot) in assetRootById where mappedRoot == rootId {
            assetsById[aid]?.isOnline = isNowOnline
        }
        appendLog("目录「\(watchRoots[idx].displayName)」已切换为\(isNowOnline ? "在线" : "切换为离线（保留缩略图浏览）")")
    }

    public func createUserAlbum(title: String) -> AlbumSummary {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = AlbumSummary(
            albumId: "album-user-\(nextSeq())",
            originLibraryId: activeLibraryId,
            title: trimmed.isEmpty ? "未命名相簿" : trimmed,
            albumKind: .userManual,
            systemSymbol: "photo.stack",
            assetCount: 0
        )
        userAlbums.append(album)
        albumMembers[album.albumId] = []
        appendLog("新建自定义相簿「\(album.title)」")
        return album
    }

    public func deleteUserAlbum(albumId: String) {
        let name = userAlbums.first(where: { $0.albumId == albumId })?.title
        userAlbums.removeAll { $0.albumId == albumId }
        albumMembers.removeValue(forKey: albumId)
        if let name {
            appendLog("已删除相簿「\(name)」")
        }
    }

    public func renameUserAlbum(albumId: String, newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = userAlbums.firstIndex(where: { $0.albumId == albumId }) else { return }
        userAlbums[idx].title = trimmed
        appendLog("已重命名相簿为「\(trimmed)」")
    }

    public func removeAssets(_ assetIds: [String], fromAlbum albumId: String) {
        guard albumMembers[albumId] != nil else { return }
        albumMembers[albumId]?.subtract(assetIds)
        syncUserAlbumCounts()
        if let name = userAlbums.first(where: { $0.albumId == albumId })?.title {
            appendLog("已从「\(name)」移出 \(assetIds.count) 项资产")
        }
    }

    public func removeWatchRoot(rootId: String) {
        let name = watchRoots.first(where: { $0.rootId == rootId })?.displayName
        watchRoots.removeAll { $0.rootId == rootId }
        let removedIds = Set(assetRootById.compactMap { $0.value == rootId ? $0.key : nil })
        for id in removedIds {
            assetsById.removeValue(forKey: id)
            assetFileURLById.removeValue(forKey: id)
            assetLiveVideoURLById.removeValue(forKey: id)
            assetRootById.removeValue(forKey: id)
        }
        assetOrder.removeAll { removedIds.contains($0) }
        for aid in albumMembers.keys {
            albumMembers[aid]?.subtract(removedIds)
        }
        finalizeWatchRootRemoval(rootId: rootId, removedIds: removedIds)
        syncUserAlbumCounts()
        rebuildPeopleClusters()
        if let name {
            appendLog("已移除只读监控目录「\(name)」")
        }
    }

    public func addAssets(_ assetIds: [String], toAlbum albumId: String) {
        guard albumMembers[albumId] != nil else { return }
        albumMembers[albumId]?.formUnion(assetIds)
        syncUserAlbumCounts()
        if let name = userAlbums.first(where: { $0.albumId == albumId })?.title {
            appendLog("已将 \(assetIds.count) 项资产加入相簿「\(name)」")
        }
    }

    public func toggleFavorite(assetId: String) -> AssetSummary? {
        guard var asset = assetsById[assetId] else { return nil }
        asset.isFavorite.toggle()
        assetsById[assetId] = asset
        return asset
    }

    public func setRating(assetId: String, rating: Int) -> AssetSummary? {
        guard var asset = assetsById[assetId] else { return nil }
        asset.rating = max(0, min(5, rating))
        assetsById[assetId] = asset
        return asset
    }

    public func toggleJobPause(jobId: String) {
        guard let idx = jobs.firstIndex(where: { $0.jobId == jobId }) else { return }
        if jobs[idx].status == .running || jobs[idx].status == .queued {
            jobs[idx].status = .paused
            appendLog("已暂停任务：\(jobs[idx].title)", jobId: jobId)
        } else if jobs[idx].status == .paused || jobs[idx].status == .failed {
            jobs[idx].status = .running
            appendLog("已恢复运行任务：\(jobs[idx].title)", jobId: jobId)
        }
        jobs[idx].updatedAt = isoNow()
    }

    public func retryJob(jobId: String) {
        guard let idx = jobs.firstIndex(where: { $0.jobId == jobId }) else { return }
        jobs[idx].failedItems = 0
        jobs[idx].status = .running
        if jobs[idx].processedItems >= jobs[idx].totalItems {
            jobs[idx].processedItems = 0
        }
        jobs[idx].updatedAt = isoNow()
        appendLog("已重新排队执行任务：\(jobs[idx].title)", jobId: jobId)
    }

    /// 供 UI 定时器按秒驱动后台队列真实推进：
    /// `immediate` 每次步进更大；`idle_only` 温和步进；`paused` 完全静止。
    @discardableResult
    public func tickBackgroundJobs() -> [BackgroundJob] {
        guard globalPolicy != .paused else { return [] }
        let stepMultiplier: Int = switch globalPolicy {
        case .immediate: 6
        case .auto: 4
        case .idleOnly: 2
        case .paused: 0
        }
        let nowISO = isoNow()
        let hasRealLocalFiles = !assetFileURLById.isEmpty
        var newlyCompleted: [BackgroundJob] = []

        var blakeCompleted = true
        for idx in jobs.indices {
            let job = jobs[idx]
            if job.jobType == "blake3_hash" && job.status != .completed {
                blakeCompleted = false
            }
        }

        for idx in jobs.indices {
            var job = jobs[idx]
            if job.status == .completed || job.status == .paused || job.status == .failed || job.totalItems <= 0 {
                continue
            }
            if hasRealLocalFiles && (
                job.jobType == "blake3_hash"
                    || job.jobType == "ocr_extract"
                    || job.jobType == "face_cluster"
                    || job.jobType == "quality_dedup"
                    || job.jobType == "semantic_embed"
                    || job.jobType == "video_timeline"
                    || job.jobType == "thumbnail_gen"
            ) {
                continue
            }
            if job.status == .queued {
                if job.jobType == "ocr_extract" && !blakeCompleted {
                    continue
                }
                job.status = .running
            }

            let step = max(1, min(stepMultiplier, job.totalItems - job.processedItems))
            job.processedItems = min(job.totalItems, job.processedItems + step)
            job.updatedAt = nowISO

            if job.jobType == "blake3_hash" {
                promotePendingHashes(count: step)
            }

            if job.processedItems >= job.totalItems {
                job.status = .completed
                job.currentItemLabel = "已完成全部 \(job.totalItems) 项"
                appendLog("后台任务完成：\(job.title)（\(job.totalItems) 项）", jobId: job.jobId)
                newlyCompleted.append(job)
            } else if !assetOrder.isEmpty {
                let sampleId = assetOrder[job.processedItems % assetOrder.count]
                if let sample = assetsById[sampleId] {
                    job.currentItemLabel = sample.primaryFilename
                }
            }
            jobs[idx] = job
        }
        return newlyCompleted
    }

    private func promotePendingHashes(count: Int) {
        var remaining = count
        while pendingHashCursor < assetOrder.count && remaining > 0 {
            let id = assetOrder[pendingHashCursor]
            pendingHashCursor += 1
            guard var asset = assetsById[id], asset.hashState == .pending else { continue }
            asset.hashState = .verified
            if var files = asset.files {
                for fIdx in files.indices { files[fIdx].hashState = .verified }
                asset.files = files
            }
            assetsById[id] = asset
            remaining -= 1
        }
    }
}
