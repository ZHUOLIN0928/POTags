import Foundation

/// 本地交互引擎与 Rust RPC 后端的行为对齐扩展（人物单张拆簇等）
public extension LocalInteractiveBackend {
    /// 单张拆簇（不是此人）：将指定资产从该人物簇移除，清理对应人脸框及 `person_tag` 中该人物名。
    /// 若该人物不再包含任何照片，则移除整个人物簇；若移出的是封面照，则顺延剩余首张作为新封面。
    @discardableResult
    func removeAssetFromPerson(assetId: String, personId: String) -> Bool {
        guard let idx = people.firstIndex(where: { $0.personId == personId }) else {
            return false
        }
        let person = people[idx]
        guard person.assetIds.contains(assetId) else {
            return false
        }

        let personName = person.name
        let remainingIds = person.assetIds.filter { $0 != assetId }
        var updatedRects = person.faceRectsByAssetId
        updatedRects.removeValue(forKey: assetId)

        if remainingIds.isEmpty {
            people.remove(at: idx)
        } else if person.coverAssetId == assetId, let nextCover = remainingIds.first {
            people[idx] = PersonCluster(
                personId: person.personId,
                name: person.name,
                coverAssetId: nextCover,
                coverFaceRect: updatedRects[nextCover],
                assetIds: remainingIds,
                faceRectsByAssetId: updatedRects,
                isFavorite: person.isFavorite
            )
        } else {
            people[idx].assetIds = remainingIds
            people[idx].faceRectsByAssetId = updatedRects
        }

        if var asset = assetsById[assetId], let existingSignals = asset.signals {
            var updatedSignals: [AssetSignal] = []
            updatedSignals.reserveCapacity(existingSignals.count)
            var changed = false

            for sig in existingSignals {
                guard sig.signalType == "person_tag" else {
                    updatedSignals.append(sig)
                    continue
                }
                if let names = sig.payloadJson?.objectValue?["names"]?.arrayValue?.compactMap(\.stringValue) {
                    let filtered = names.filter { $0 != personName }
                    if filtered != names {
                        changed = true
                        if !filtered.isEmpty {
                            updatedSignals.append(
                                AssetSignal(
                                    signalId: sig.signalId,
                                    signalType: sig.signalType,
                                    extractorName: sig.extractorName,
                                    extractorVersion: sig.extractorVersion,
                                    confidence: sig.confidence,
                                    textSummary: filtered.joined(separator: "、"),
                                    payloadJson: .object(["names": .array(filtered.map { .string($0) })])
                                )
                            )
                        }
                        continue
                    }
                } else if sig.textSummary == personName {
                    changed = true
                    continue
                }
                updatedSignals.append(sig)
            }

            if changed {
                asset.signals = updatedSignals
                assetsById[assetId] = asset
                searchCorpusByAssetId.removeValue(forKey: assetId)
            }
        }

        let filename = assetsById[assetId]?.primaryFilename ?? assetId
        appendLog("已将「\(filename)」移出人物「\(personName)」", jobId: "job-faces")
        return true
    }

    /// 维护本地画质与重复照片检测后台任务进度（jobId = `job-quality-dedup`）
    func updateQualityDedupJob(processed: Int, total: Int, currentLabel: String, completed: Bool) {
        let nowISO = Date().ISO8601Format()
        if let idx = jobs.firstIndex(where: { $0.jobId == "job-quality-dedup" }) {
            jobs[idx].totalItems = max(1, total)
            jobs[idx].processedItems = min(total, processed)
            jobs[idx].status = completed ? .completed : .running
            jobs[idx].currentItemLabel = currentLabel
            jobs[idx].updatedAt = nowISO
        } else {
            jobs.insert(
                BackgroundJob(
                    jobId: "job-quality-dedup",
                    jobType: "quality_dedup",
                    title: "画质与重复照片检测",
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

    /// 批量替换写入 `quality_score` 与 `phash` 信号，完整保留 `ocr_text`、`ai_provenance`、`person_tag` 等其余信号。
    func applyQualityAndDedupSignals(_ signalsByAssetId: [String: [AssetSignal]]) {
        guard !signalsByAssetId.isEmpty else { return }
        var dupCount = 0
        var blurCount = 0

        for (aid, newSignals) in signalsByAssetId {
            guard var asset = assetsById[aid] else { continue }
            var merged = (asset.signals ?? []).filter {
                $0.signalType != "quality_score" && $0.signalType != "phash"
            }
            merged.append(contentsOf: newSignals)
            asset.signals = merged
            assetsById[aid] = asset
            searchCorpusByAssetId.removeValue(forKey: aid)

            if newSignals.contains(where: {
                $0.signalType == "phash" && $0.payloadJson?.objectValue?["is_duplicate"]?.boolValue == true
            }) {
                dupCount += 1
            }
            if newSignals.contains(where: {
                $0.signalType == "quality_score" && $0.payloadJson?.objectValue?["is_blurry"]?.boolValue == true
            }) {
                blurCount += 1
            }
        }

        appendLog(
            "画质与重复照片检测完成：共分析 \(signalsByAssetId.count) 张，发现 \(dupCount) 张重复、\(blurCount) 张模糊",
            jobId: "job-quality-dedup"
        )
    }

    /// 构建本地导入后的完整初始后台任务队列（覆盖导入、BLAKE3、来源、OCR、人脸、画质去重、SigLIP2 语义与视频时间轴）
    func buildInitialLocalJobs(
        totalCount: Int,
        photoCount: Int,
        videoCount: Int,
        blakeProcessed: Int,
        aiProcessed: Int,
        firstPendingName: String,
        policy: JobPolicy,
        nowISO: String
    ) -> [BackgroundJob] {
        let queuedOrPaused: JobStatus = policy == .paused ? .paused : .queued
        var result: [BackgroundJob] = [
            BackgroundJob(
                jobId: "job-quick-scan",
                jobType: "quick_scan",
                title: "导入照片目录",
                status: .completed,
                schedulePolicy: .immediate,
                totalItems: max(totalCount, 1),
                processedItems: max(totalCount, 1),
                failedItems: 0,
                currentItemLabel: "已完成全部 \(totalCount) 项",
                updatedAt: nowISO
            ),
            BackgroundJob(
                jobId: "job-blake3",
                jobType: "blake3_hash",
                title: "文件完整性校验",
                status: totalCount > blakeProcessed ? (policy == .paused ? .paused : .running) : .completed,
                schedulePolicy: policy,
                totalItems: max(totalCount, 1),
                processedItems: max(blakeProcessed, totalCount == 0 ? 1 : 0),
                failedItems: 0,
                currentItemLabel: firstPendingName,
                updatedAt: nowISO
            ),
            BackgroundJob(
                jobId: "job-ai-provenance",
                jobType: "ai_provenance",
                title: "来源与 C2PA 识别",
                status: totalCount > aiProcessed ? (policy == .paused ? .paused : .running) : .completed,
                schedulePolicy: policy,
                totalItems: max(totalCount, 1),
                processedItems: max(aiProcessed, totalCount == 0 ? 1 : 0),
                failedItems: 0,
                currentItemLabel: firstPendingName,
                updatedAt: nowISO
            ),
            BackgroundJob(
                jobId: "job-ocr",
                jobType: "ocr_extract",
                title: "图中文字识别 (OCR)",
                status: photoCount > 0 ? queuedOrPaused : .completed,
                schedulePolicy: policy,
                totalItems: max(photoCount, 1),
                processedItems: 0,
                failedItems: 0,
                currentItemLabel: "等待整理",
                updatedAt: nowISO
            ),
            BackgroundJob(
                jobId: "job-faces",
                jobType: "face_cluster",
                title: "人物人脸检测与聚类",
                status: photoCount > 0 ? queuedOrPaused : .completed,
                schedulePolicy: policy,
                totalItems: max(photoCount, 1),
                processedItems: 0,
                failedItems: 0,
                currentItemLabel: "等待人脸扫描",
                updatedAt: nowISO
            ),
            BackgroundJob(
                jobId: "job-quality-dedup",
                jobType: "quality_dedup",
                title: "重复与模糊照片检测",
                status: photoCount > 0 ? queuedOrPaused : .completed,
                schedulePolicy: policy,
                totalItems: max(photoCount, 1),
                processedItems: 0,
                failedItems: 0,
                currentItemLabel: "等待画质与感知哈希分析",
                updatedAt: nowISO
            ),
            BackgroundJob(
                jobId: "job-semantic",
                jobType: "semantic_embed",
                title: "开放语义与物体识别 (SigLIP2)",
                status: totalCount > 0 ? queuedOrPaused : .completed,
                schedulePolicy: policy,
                totalItems: max(totalCount, 1),
                processedItems: 0,
                failedItems: 0,
                currentItemLabel: "正在连接本地语义引擎",
                updatedAt: nowISO
            )
        ]
        if videoCount > 0 {
            result.append(
                BackgroundJob(
                    jobId: "job-video-timeline",
                    jobType: "video_timeline",
                    title: "视频时间轴与语义解析",
                    status: queuedOrPaused,
                    schedulePolicy: policy,
                    totalItems: videoCount,
                    processedItems: 0,
                    failedItems: 0,
                    currentItemLabel: "等待 AVFoundation 关键帧抽帧",
                    updatedAt: nowISO
                )
            )
        }
        return result
    }

    /// 预计算并缓存单资产小写检索语料，彻底消除每次按键对全部资产重复 `.lowercased()` 与 JSON 拆包分配
    func searchCorpus(for asset: AssetSummary) -> String {
        if let cached = searchCorpusByAssetId[asset.assetId] {
            return cached
        }
        var parts: [String] = [
            asset.primaryFilename,
            asset.aiProvenanceKind.displayName,
            asset.mediaKind.displayName
        ]
        if let model = asset.displayCamera { parts.append(model) }
        if let loc = asset.locationLabel {
            parts.append(loc)
            let aliases = LocationGeoService.searchableAliases(forLocationLabel: loc)
            if !aliases.isEmpty { parts.append(aliases) }
        }
        if let signals = asset.signals {
            for sig in signals {
                if let text = sig.textSummary, !text.isEmpty {
                    parts.append(text)
                }
                if let obj = sig.payloadJson?.objectValue {
                    for key in ["names", "tags", "lines"] {
                        if let arr = obj[key]?.arrayValue {
                            for item in arr {
                                if let s = item.stringValue, !s.isEmpty {
                                    parts.append(s)
                                }
                            }
                        }
                    }
                }
            }
        }
        let corpus = parts.joined(separator: "\n").lowercased()
        searchCorpusByAssetId[asset.assetId] = corpus
        return corpus
    }

    /// 批量写入 Apple CoreLocation 精修后的地名并失效对应搜索语料缓存
    func updateAssetLocationLabels(_ updates: [String: String]) {
        updateAssetLocationLabels(updates, forLibrary: currentLibraryMetadata().id)
    }

    package func updateAssetLocationLabels(_ updates: [String: String], forLibrary libraryID: String) {
        guard !updates.isEmpty, !Task.isCancelled, currentLibraryMetadata().id == libraryID else { return }
        for (aid, label) in updates {
            guard var asset = assetsById[aid] else { continue }
            if asset.locationLabel != label {
                asset.setResolvedPlace(label)
                assetsById[aid] = asset
                searchCorpusByAssetId.removeValue(forKey: aid)
            }
        }
    }

    /// 启动缓存批量恢复 OCR 信号：单次 Actor 跃迁写入全部命中项，避免 N 次逐条异步通信与重建
    func applyBatchOCRSignals(
        _ entries: [(assetId: String, lines: [String], confidence: Double, fullText: String)]
    ) -> [String: AssetSignal] {
        guard !entries.isEmpty else { return [:] }
        var created: [String: AssetSignal] = [:]
        created.reserveCapacity(entries.count)

        for entry in entries {
            guard var asset = assetsById[entry.assetId] else { continue }
            let signalId = "sig-ocr-cached-\(entry.assetId)"
            let sig = AssetSignal(
                signalId: signalId,
                signalType: "ocr_text",
                extractorName: "apple_vision_ocr",
                extractorVersion: "macOS27",
                confidence: entry.confidence,
                textSummary: entry.fullText,
                payloadJson: .object(["lines": .array(entry.lines.map { .string($0) })])
            )
            var sigs = asset.signals ?? []
            sigs.removeAll { $0.signalType == "ocr_text" }
            sigs.append(sig)
            asset.signals = sigs
            assetsById[entry.assetId] = asset
            searchCorpusByAssetId.removeValue(forKey: entry.assetId)
            created[entry.assetId] = sig
        }
        return created
    }

    /// 本地同步处理 `user_tags` 动作（add / remove / reject / set_note），与 Rust `personal_concepts.rs` 协议 100% 对齐
    func applyLocalUserTagAction(asset: inout AssetSummary, payload: JSONValue) -> AssetsUpsertSignalResult {
        let obj = payload.objectValue ?? [:]
        let action = obj["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "add"
        let incomingTags: [String] = (obj["tags"]?.arrayValue ?? [])
            .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0 != "__note__" }
        let incomingNote = obj["note"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        var signals = asset.signals ?? []
        let existingObj = signals.first(where: { $0.extractorName == "user_tags" })?.payloadJson?.objectValue
        var posTags = existingObj?["tags"]?.arrayValue?.compactMap(\.stringValue) ?? []
        var rejectedTags = existingObj?["rejected_tags"]?.arrayValue?.compactMap(\.stringValue) ?? []
        var note = existingObj?["note"]?.stringValue ?? ""

        switch action {
        case "add":
            for tag in incomingTags {
                rejectedTags.removeAll { $0 == tag }
                if !posTags.contains(tag) { posTags.append(tag) }
            }
            if let incomingNote { note = incomingNote }
        case "remove":
            let removeSet = Set(incomingTags)
            posTags.removeAll { removeSet.contains($0) }
            rejectedTags.removeAll { removeSet.contains($0) }
        case "reject":
            for tag in incomingTags {
                posTags.removeAll { $0 == tag }
                if !rejectedTags.contains(tag) { rejectedTags.append(tag) }
            }
            let rejSet = Set(incomingTags)
            for idx in signals.indices where signals[idx].extractorName == "potags_auto_tags" {
                if var autoObj = signals[idx].payloadJson?.objectValue,
                   let arr = autoObj["tags"]?.arrayValue {
                    let filtered = arr.filter { item in
                        guard let t = item.objectValue?["tag"]?.stringValue else { return true }
                        return !rejSet.contains(t)
                    }
                    autoObj["tags"] = .array(filtered)
                    let summary = filtered.compactMap { $0.objectValue?["tag"]?.stringValue }.joined(separator: " ")
                    signals[idx] = AssetSignal(
                        signalId: signals[idx].signalId,
                        signalType: signals[idx].signalType,
                        extractorName: signals[idx].extractorName,
                        extractorVersion: signals[idx].extractorVersion,
                        confidence: signals[idx].confidence,
                        textSummary: summary,
                        payloadJson: .object(autoObj)
                    )
                }
            }
        case "set_note":
            if let incomingNote { note = incomingNote }
        default:
            break
        }

        let sigId = "signal-\(asset.assetId)-user-tags"
        var summaryParts = posTags
        if !note.isEmpty { summaryParts.append(note) }
        let updatedPayload: JSONValue = .object([
            "tags": .array(posTags.map { .string($0) }),
            "rejected_tags": .array(rejectedTags.map { .string($0) }),
            "note": .string(note)
        ])
        let updatedSig = AssetSignal(
            signalId: sigId,
            signalType: "exif_extended",
            extractorName: "user_tags",
            extractorVersion: "1",
            confidence: 1.0,
            textSummary: summaryParts.joined(separator: " "),
            payloadJson: updatedPayload
        )
        signals.removeAll { $0.extractorName == "user_tags" }
        signals.append(updatedSig)
        asset.signals = signals
        assetsById[asset.assetId] = asset
        searchCorpusByAssetId.removeValue(forKey: asset.assetId)

        let protoInfo: JSONValue = .object([
            "action": .string(action),
            "asset_id": .string(asset.assetId),
            "prototypes": .array([])
        ])
        return AssetsUpsertSignalResult(signalId: sigId, userTags: protoInfo)
    }

    /// 启动缓存批量恢复用户自定义标签与备注
    func applyBatchUserTagRecords(_ recordsByAssetId: [String: CachedUserTagRecord]) -> [String: AssetSignal] {
        guard !recordsByAssetId.isEmpty else { return [:] }
        var created: [String: AssetSignal] = [:]
        created.reserveCapacity(recordsByAssetId.count)
        for (aid, rec) in recordsByAssetId {
            guard var asset = assetsById[aid], !rec.isEmpty else { continue }
            var summaryParts = rec.tags
            if !rec.note.isEmpty { summaryParts.append(rec.note) }
            let sig = AssetSignal(
                signalId: "signal-\(aid)-user-tags",
                signalType: "exif_extended",
                extractorName: "user_tags",
                extractorVersion: "1",
                confidence: 1.0,
                textSummary: summaryParts.joined(separator: " "),
                payloadJson: .object([
                    "tags": .array(rec.tags.map { .string($0) }),
                    "rejected_tags": .array(rec.rejectedTags.map { .string($0) }),
                    "note": .string(rec.note)
                ])
            )
            var sigs = asset.signals ?? []
            sigs.removeAll { $0.extractorName == "user_tags" }
            sigs.append(sig)
            asset.signals = sigs
            assetsById[aid] = asset
            searchCorpusByAssetId.removeValue(forKey: aid)
            created[aid] = sig
        }
        return created
    }
}
