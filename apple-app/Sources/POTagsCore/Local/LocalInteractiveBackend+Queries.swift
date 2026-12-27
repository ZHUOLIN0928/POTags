import Foundation

extension LocalInteractiveBackend {
    // MARK: - Asset, Search, Album & Job Contract Queries

    public func assetsList(_ params: AssetsListParams) async throws -> AssetsListResult {
        var list = assetOrder.compactMap { id -> AssetSummary? in
            guard !vaultedAssetIds.contains(id) else { return nil }
            return assetsById[id]
        }

        if let albumId = params.albumId {
            list = filterByAlbum(list, albumId: albumId)
        }
        if let provenance = params.aiProvenanceKind {
            list = list.filter { $0.aiProvenanceKind == provenance }
        }
        if let onlineOnly = params.onlineOnly {
            list = list.filter { $0.isOnline == onlineOnly }
        }

        let total = list.count
        let offset = Int(params.cursor ?? "0") ?? 0
        let safeOffset = min(max(0, offset), total)
        let end = min(total, safeOffset + max(1, params.limit))
        let page = Array(list[safeOffset..<end])
        let nextCursor = end < total ? String(end) : nil

        return AssetsListResult(items: page, nextCursor: nextCursor, totalCount: total)
    }

    public func assetsDetail(_ params: AssetsDetailParams) async throws -> AssetsDetailResult {
        guard let asset = assetsById[params.assetId] else {
            throw POTagsBackendError.rpc(code: .assetNotFound, rawCode: -32003, message: "未找到资产 \(params.assetId)")
        }
        return AssetsDetailResult(
            asset: asset,
            files: asset.files ?? [],
            signals: asset.signals ?? []
        )
    }

    public func assetsUpsertSignal(_ params: AssetsUpsertSignalParams) async throws -> AssetsUpsertSignalResult {
        guard var asset = assetsById[params.assetId] else {
            throw POTagsBackendError.rpc(code: .assetNotFound, rawCode: -32003, message: "未找到资产 \(params.assetId)")
        }
        if params.extractorName == "user_tags" {
            return applyLocalUserTagAction(asset: &asset, payload: params.payloadJson)
        }
        if params.extractorName == "potags_privacy_guard" {
            return applyLocalPrivacyGuardAction(asset: &asset, payload: params.payloadJson)
        }
        let sigId = "sig-\(nextSeq())"
        let newSignal = AssetSignal(
            signalId: sigId,
            signalType: params.signalType,
            extractorName: params.extractorName,
            extractorVersion: params.extractorVersion,
            confidence: params.confidence,
            textSummary: params.textSummary,
            payloadJson: params.payloadJson
        )
        var existing = asset.signals ?? []
        existing.removeAll { $0.signalType == params.signalType && $0.extractorName == params.extractorName }
        existing.append(newSignal)
        asset.signals = existing
        assetsById[params.assetId] = asset
        searchCorpusByAssetId.removeValue(forKey: params.assetId)
        appendLog("已写入多维信号 [\(params.signalType)] 到 \(asset.primaryFilename)")
        return AssetsUpsertSignalResult(signalId: sigId)
    }

    public func searchQuery(_ params: SearchQueryParams) async throws -> SearchQueryResult {
        let q = params.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let terms = LocationGeoService.extractSearchTerms(from: q)
        let filters = params.filters
        let range = CaptureRange(filters)
        var personAssetsByTerm: [String: Set<String>] = [:]
        for term in terms {
            let hits = Set(
                people
                    .filter { !hiddenPersonIds.contains($0.personId) && $0.name.lowercased().contains(term) }
                    .flatMap(\.assetIds)
            )
            if !hits.isEmpty { personAssetsByTerm[term] = hits }
        }

        var candidates: [AssetSummary] = []
        candidates.reserveCapacity(min(assetOrder.count, max(16, params.limit)))
        for id in assetOrder {
            guard !vaultedAssetIds.contains(id), let asset = assetsById[id] else { continue }
            if let range, !range.contains(asset.capturedAt ?? asset.importedAt) { continue }
            if let filters {
                if let prov = filters.aiProvenanceKind, asset.aiProvenanceKind != prov { continue }
                if let media = filters.mediaKind, asset.mediaKind != media { continue }
                if let hasOcr = filters.hasOcr, asset.hasOCRText != hasOcr { continue }
            }
            if !terms.isEmpty {
                let corpus = searchCorpus(for: asset)
                let allMatched = terms.allSatisfy { term in
                    let isFavTerm = term == "收藏" || term == "favorite" || term == "fav"
                    return (personAssetsByTerm[term]?.contains(id) == true)
                        || (isFavTerm && asset.isFavorite)
                        || corpus.contains(term)
                }
                if allMatched {
                    candidates.append(asset)
                }
            } else {
                candidates.append(asset)
            }
        }

        let limited = candidates.count > max(1, params.limit)
            ? Array(candidates.prefix(max(1, params.limit)))
            : candidates
        return SearchQueryResult(items: limited, totalMatched: candidates.count)
    }

    public func albumsList(_ params: AlbumsListParams) async throws -> AlbumsListResult {
        return buildSmartAlbumsListResult()
    }

    public func jobsStatus(_ params: JobsStatusParams) async throws -> JobsStatusResult {
        let total = jobs.reduce(0) { $0 + max(1, $1.totalItems) }
        let processed = jobs.reduce(0) { $0 + min($1.totalItems, $1.processedItems) }
        let progress = total > 0 ? min(1.0, Double(processed) / Double(total)) : 1.0

        let hasRunning = jobs.contains { $0.status == .running }
        let hasQueued = jobs.contains { $0.status == .queued }
        let pct = Int((progress * 100).rounded())

        let summary: String
        if globalPolicy == .paused {
            summary = "队列已暂停 · \(pct)%"
        } else if !hasRunning && !hasQueued {
            summary = "已完成 · 全部就绪"
        } else if globalPolicy == .immediate {
            summary = "全力处理中 · \(pct)%"
        } else if globalPolicy == .auto {
            summary = "智能调度中 · \(pct)%"
        } else {
            summary = "闲时索引中 · \(pct)%"
        }

        let snap = SystemResourceMetrics.sample()
        resourceBudget = ResourceBudget(
            memoryFootprintMb: snap.processFootprintMB,
            externalCacheUsedMb: max(resourceBudget.externalCacheUsedMb, ThumbnailCache.shared.diskCacheUsageMB()),
            onAcPower: snap.onACPower,
            cpuUsagePct: snap.systemCPUUsagePct,
            availableMemoryPct: snap.availableMemoryPct,
            autoTierLabel: resourceBudget.autoTierLabel
        )
        return JobsStatusResult(
            globalPolicy: globalPolicy,
            overallProgress: progress,
            activeSummary: summary,
            resourceBudget: resourceBudget,
            jobs: jobs
        )
    }

    public func jobsSetPolicy(_ params: JobsSetPolicyParams) async throws -> JobsSetPolicyResult {
        globalPolicy = params.policy
        let nowISO = isoNow()
        for idx in jobs.indices {
            if jobs[idx].status == .completed || jobs[idx].status == .failed { continue }
            if jobs[idx].jobType == "semantic_embed" && jobs[idx].processedItems == 0 { continue }
            jobs[idx].schedulePolicy = params.policy
            switch params.policy {
            case .paused:
                jobs[idx].status = .paused
            case .idleOnly, .auto, .immediate:
                if jobs[idx].status == .paused {
                    jobs[idx].status = .running
                }
            }
            jobs[idx].updatedAt = nowISO
        }
        appendLog("调度策略已切换为：\(params.policy.displayName)")
        return JobsSetPolicyResult(appliedPolicy: params.policy)
    }

    // MARK: - Local UI Query Helpers

    public func currentLibraryMetadata() -> (id: String, name: String, dbDir: String) {
        (activeLibraryId, activeLibraryName, activeLibraryDbDir)
    }

    public func listWatchRoots() -> [WatchRootInfo] {
        watchRoots
    }

    public func listAttachedLibraries() -> [AttachedLibraryInfo] {
        attachedLibraries
    }

    public func recentLogs() -> [TaskLogEntry] {
        taskLogs
    }

    public func resolveLocalFilePath(for assetId: String) -> String? {
        guard let asset = assetsById[assetId], asset.isOnline else { return nil }
        return assetFileURLById[assetId]
    }

    public func resolveLiveVideoPath(for assetId: String) -> String? {
        guard let asset = assetsById[assetId], asset.isOnline else { return nil }
        return assetLiveVideoURLById[assetId]
    }

    public func resolveOnlineFilePaths(for assetIds: [String]) -> [String: String] {
        var map: [String: String] = [:]
        for id in assetIds {
            if let asset = assetsById[id], asset.isOnline, let path = assetFileURLById[id] {
                map[id] = path
            }
        }
        return map
    }

    public func allOnlineFilePaths() -> [String: String] {
        var map: [String: String] = [:]
        map.reserveCapacity(assetFileURLById.count)
        for (id, path) in assetFileURLById {
            if assetsById[id]?.isOnline == true {
                map[id] = path
            }
        }
        return map
    }

    public func listPeople() -> [PersonCluster] {
        people.filter { !hiddenPersonIds.contains($0.personId) }
    }

    public func hiddenPeopleCount() -> Int {
        people.filter { hiddenPersonIds.contains($0.personId) }.count
    }

    public func allAssetSnapshot() -> (assets: [AssetSummary], paths: [String: String], albumMembers: [String: Set<String>]) {
        let ordered = assetOrder.compactMap { id -> AssetSummary? in
            guard !vaultedAssetIds.contains(id) else { return nil }
            return assetsById[id]
        }
        let onlinePaths = allOnlineFilePaths()
        return (ordered, onlinePaths, albumMembers)
    }

    public func assetsForPerson(personId: String) -> [AssetSummary] {
        guard let person = people.first(where: { $0.personId == personId }) else { return [] }
        let set = Set(person.assetIds)
        return assetOrder.compactMap { id in
            set.contains(id) ? assetsById[id] : nil
        }
    }

    private func filterByAlbum(_ list: [AssetSummary], albumId: String) -> [AssetSummary] {
        switch albumId {
        case "smart-photos":
            return list.filter { $0.mediaKind != .video }
        case "smart-videos":
            return list.filter { $0.mediaKind == .video }
        case "smart-recent":
            return Array(list.prefix(50))
        case "smart-camera":
            return list.filter { $0.aiProvenanceKind == .cameraOriginal || $0.aiProvenanceKind == .c2paVerified }
        case "smart-ai-generated":
            return list.filter { $0.aiProvenanceKind == .aiGenerated || $0.aiProvenanceKind == .aiAssisted }
        case "smart-has-ocr":
            return list.filter { $0.hasOCRText }
        case "smart-offline":
            return list.filter { !$0.isOnline }
        case "smart-favorites":
            return list.filter { $0.isFavorite }
        case "smart-duplicates":
            return list.filter { $0.signals?.contains(where: { $0.signalType == "phash" && $0.payloadJson?.objectValue?["is_duplicate"]?.boolValue == true }) == true }
        case "smart-blurry":
            return list.filter { $0.signals?.contains(where: { $0.signalType == "quality_score" && $0.payloadJson?.objectValue?["is_blurry"]?.boolValue == true }) == true }
        case "smart-documents-receipts":
            return list.filter { $0.signals?.contains(where: { $0.extractorName == "potags_privacy_guard" && $0.payloadJson?.objectValue?["is_document_or_receipt"]?.boolValue == true }) == true }
        case "smart-qrcodes":
            return list.filter { $0.signals?.contains(where: { $0.signalType == "qr_code" && $0.payloadJson?.objectValue?["has_qr_code"]?.boolValue == true }) == true }
        case "smart-privacy-review":
            return list.filter { $0.signals?.contains(where: { $0.extractorName == "potags_privacy_guard" && $0.payloadJson?.objectValue?["suggest_vault"]?.boolValue == true }) == true }
        default:
            let memberSet = albumMembers[albumId] ?? []
            return list.filter { memberSet.contains($0.assetId) }
        }
    }
}
