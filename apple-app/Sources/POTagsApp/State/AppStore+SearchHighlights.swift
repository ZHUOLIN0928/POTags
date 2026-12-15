import Foundation
import POTagsCore

/// Apple Photos 风格搜索高亮匹配引擎：
/// - 将当前搜索词与每张照片的 OCR 文本块坐标、人脸姓名与归一化坐标、媒体/来源/收藏图标精确对齐；
/// - 供照片墙网格（黄色角标高亮）与大图舞台（黄色荧光框高亮）实时消费。
@MainActor
public extension AppStore {
    /// 按当前激活的搜索范围（全部 / 文字 / 文件名 / 人物 / 物体）精细筛选候选资产（供 `AppStore.refreshAssets()` 接入）
    func filterAssetsByActiveSearchScope(_ candidates: [AssetSummary], query: String) -> [AssetSummary] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = searchHighlightState.scope
        guard scope != .all, !q.isEmpty else { return candidates }

        let lower = q.lowercased()
        let matchingPeopleIds: Set<String> = scope == .people
            ? Set(people.filter { $0.name.lowercased().contains(lower) }.flatMap(\.assetIds))
            : []
        let peopleById: [String: String] = scope == .people
            ? Dictionary(people.map { ($0.personId, $0.name) }, uniquingKeysWith: { first, _ in first })
            : [:]

        return candidates.filter { asset in
            let channels = searchHighlightState.matchMetaByAssetId[asset.assetId]?.channels ?? asset.matchMeta?.channels ?? []
            switch scope {
            case .all:
                return true
            case .semantic:
                return channels.contains("semantic")
                    || channels.contains("personal")
                    || searchHighlightState.semanticMatchedAssetIds.contains(asset.assetId)
                    || matchesBackendSceneTag(signals: effectiveSignals(for: asset, overrideSignals: nil), lowerQuery: lower)
            case .text:
                if channels.contains("ocr") || channels.contains("transcript") || channels.contains("fts") { return true }
                if asset.ocrTextSummary?.lowercased().contains(lower) == true { return true }
                if let cached = searchHighlightState.ocrBlocksByAssetId[asset.assetId],
                   cached.contains(where: { $0.text.lowercased().contains(lower) }) {
                    return true
                }
                let signals = effectiveSignals(for: asset, overrideSignals: nil)
                return matchesBackendOCR(signals: signals, asset: asset, lowerQuery: lower)
            case .filename:
                return channels.contains("filename") || asset.primaryFilename.lowercased().contains(lower)
            case .people:
                if channels.contains("person") || matchingPeopleIds.contains(asset.assetId) { return true }
                let signals = effectiveSignals(for: asset, overrideSignals: nil)
                return !extractMatchedBackendFaces(from: signals, asset: asset, lowerQuery: lower, peopleById: peopleById).isEmpty
                    || matchesBackendPersonSignals(signals: signals, lowerQuery: lower)
            case .object:
                if channels.contains("semantic") || channels.contains("personal") || channels.contains("user_tag") { return true }
                let signals = effectiveSignals(for: asset, overrideSignals: nil)
                return !extractMatchedBackendObjects(from: signals, asset: asset, lowerQuery: lower).isEmpty
                    || matchesBackendSceneTag(signals: signals, lowerQuery: lower)
                    || searchHighlightState.semanticMatchedAssetIds.contains(asset.assetId)
            }
        }
    }

    func rebuildSearchHighlights(query rawQuery: String, assets targetAssets: [AssetSummary]) {
        let q = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            searchHighlightState.clearMatches()
            return
        }
        let lower = q.lowercased()
        let matchingPeople = people
            .filter { $0.name.lowercased().contains(lower) }
            .map { (person: $0, assetIdSet: Set($0.assetIds)) }
        let peopleById = Dictionary(people.map { ($0.personId, $0.name) }, uniquingKeysWith: { first, _ in first })
        var map: [String: AssetSearchMatch] = [:]
        map.reserveCapacity(targetAssets.count)

        for asset in targetAssets {
            map[asset.assetId] = buildSearchMatch(
                for: asset,
                rawQuery: q,
                lowerQuery: lower,
                matchingPeople: matchingPeople,
                peopleById: peopleById
            )
        }

        searchHighlightState.activeQuery = q
        searchHighlightState.matchesByAssetId = map
        searchHighlightState.isOverlayVisible = true
        searchHighlightState.revision &+= 1
    }

    /// 打开搜索结果大图时，若当前照片命中的坐标框尚未加载，立即按需补齐并刷新黄色高亮：
    /// - `.unixSocketRPC` 模式：按需拉取 `assets.detail` 信号并解析后端 OCR / 人脸 / YOLOX 物体坐标框；
    /// - 本地模式：按需调用 Apple Vision 提取逐行 OCR 坐标框。
    func ensureSearchHighlightBlocks(for asset: AssetSummary) async {
        let q = searchHighlightState.activeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, asset.mediaKind != .video else { return }

        if dataSourceMode == .unixSocketRPC {
            let detailSignals: [AssetSignal]
            let targetAsset: AssetSummary

            if let existingDetail = selectionState.validDetail(for: asset.assetId), !existingDetail.signals.isEmpty {
                detailSignals = existingDetail.signals
                targetAsset = existingDetail.asset
            } else if let fetched = try? await activeClient.assetsDetail(AssetsDetailParams(assetId: asset.assetId)) {
                guard !Task.isCancelled else { return }
                detailSignals = fetched.signals
                targetAsset = fetched.asset
                if selectionState.primarySelectedAssetId == asset.assetId
                    && selectionState.validDetail(for: asset.assetId) == nil {
                    selectionState.selectedAssetDetail = fetched
                }
            } else {
                return
            }

            let latestQuery = searchHighlightState.activeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !latestQuery.isEmpty else { return }
            let parsedOCR = extractBackendOCRBlocks(from: detailSignals, asset: targetAsset)
            if !parsedOCR.isEmpty {
                searchHighlightState.cacheOCRBlocks(parsedOCR, for: asset.assetId)
            }
            let lower = latestQuery.lowercased()
            let matchingPeople = people
                .filter { $0.name.lowercased().contains(lower) }
                .map { (person: $0, assetIdSet: Set($0.assetIds)) }
            let peopleById = Dictionary(people.map { ($0.personId, $0.name) }, uniquingKeysWith: { first, _ in first })
            let updated = buildSearchMatch(
                for: targetAsset,
                rawQuery: latestQuery,
                lowerQuery: lower,
                matchingPeople: matchingPeople,
                peopleById: peopleById,
                overrideSignals: detailSignals
            )
            if searchHighlightState.matchesByAssetId[asset.assetId] != updated {
                searchHighlightState.matchesByAssetId[asset.assetId] = updated
                searchHighlightState.revision &+= 1
            }
            return
        }

        guard searchHighlightState.ocrBlocksByAssetId[asset.assetId] == nil else { return }
        guard let path = await resolveLocalFilePath(for: asset.assetId) else { return }
        guard let result = try? await ocrService.recognizeText(atFilePath: path, priority: .userInitiated, fastMode: false) else {
            return
        }
        searchHighlightState.cacheOCRBlocks(result.blocks, for: asset.assetId)
        guard !searchHighlightState.activeQuery.isEmpty else { return }
        let lower = searchHighlightState.activeQuery.lowercased()
        let matchingPeople = people
            .filter { $0.name.lowercased().contains(lower) }
            .map { (person: $0, assetIdSet: Set($0.assetIds)) }
        let peopleById = Dictionary(people.map { ($0.personId, $0.name) }, uniquingKeysWith: { first, _ in first })
        searchHighlightState.matchesByAssetId[asset.assetId] = buildSearchMatch(
            for: asset,
            rawQuery: searchHighlightState.activeQuery,
            lowerQuery: lower,
            matchingPeople: matchingPeople,
            peopleById: peopleById
        )
        searchHighlightState.revision &+= 1
    }

    private func buildSearchMatch(
        for asset: AssetSummary,
        rawQuery: String,
        lowerQuery lower: String,
        matchingPeople: [(person: PersonCluster, assetIdSet: Set<String>)],
        peopleById: [String: String],
        overrideSignals: [AssetSignal]? = nil
    ) -> AssetSearchMatch {
        var badges: Set<SearchMatchedBadge> = []
        var matchedBlocks: [VisionTextBlock] = []
        var matchedFaces: [SearchMatchedFace] = []
        var matchedObjects: [SearchMatchedObject] = []
        var pillParts: [String] = []

        let scope = searchHighlightState.scope
        let signals = effectiveSignals(for: asset, overrideSignals: overrideSignals)

        // 1. OCR 文字块精确坐标匹配（兼容本地 Vision 缓存与后端 RPC `ocr_text` 对象数组）
        if scope == .all || scope == .text {
            let candidateOCRBlocks: [VisionTextBlock]
            if let cachedBlocks = searchHighlightState.ocrBlocksByAssetId[asset.assetId], !cachedBlocks.isEmpty {
                candidateOCRBlocks = cachedBlocks
            } else {
                candidateOCRBlocks = extractBackendOCRBlocks(from: signals, asset: asset)
            }
            for block in candidateOCRBlocks where block.text.lowercased().contains(lower) {
                matchedBlocks.append(block)
            }
            let signalOCRSummaryMatched = signals.contains { signal in
                (signal.signalType == "ocr_text" || signal.extractorName == "potags_video_asr")
                    && (signal.textSummary?.lowercased().contains(lower) == true)
            }
            let asrMatchedTime: String? = {
                guard asset.mediaKind == .video,
                      let asrSig = signals.first(where: { $0.extractorName == "potags_video_asr" }),
                      let segs = asrSig.payloadJson?.objectValue?["segments"]?.arrayValue else { return nil }
                for entry in segs {
                    guard let obj = entry.objectValue,
                          let text = obj["text"]?.stringValue,
                          text.lowercased().contains(lower) else { continue }
                    let startMs = Self.jsonDouble(obj["start_ms"]).map { Int($0.rounded()) } ?? 0
                    return VideoTimelineSegmentPresentation.formatTimestamp(ms: startMs)
                }
                return nil
            }()
            let ocrSummaryMatched = (asset.ocrTextSummary?.lowercased().contains(lower) == true)
                || signalOCRSummaryMatched
                || asrMatchedTime != nil
            if !matchedBlocks.isEmpty || ocrSummaryMatched {
                badges.insert(.ocrText)
                if let asrTime = asrMatchedTime {
                    pillParts.append("字幕 · \(asrTime)")
                } else if let first = matchedBlocks.first?.text {
                    pillParts.append(String(first.prefix(12)))
                } else {
                    pillParts.append("文字「\(rawQuery)」")
                }
            }
        }

        // 2. 人脸精确坐标匹配（先兼容本地 `people`，再补齐后端 RPC `face_summary` / `person_tag` 信号）
        if scope == .all || scope == .people {
            for entry in matchingPeople where entry.assetIdSet.contains(asset.assetId) {
                let person = entry.person
                badges.insert(.person)
                if let rect = person.faceRectsByAssetId[asset.assetId]
                    ?? (person.coverAssetId == asset.assetId ? person.coverFaceRect : nil) {
                    matchedFaces.append(
                        SearchMatchedFace(id: "\(person.personId)-\(asset.assetId)", name: person.name, normalizedRect: rect)
                    )
                }
                if !pillParts.contains(person.name) { pillParts.append(person.name) }
            }
            let backendFaces = extractMatchedBackendFaces(from: signals, asset: asset, lowerQuery: lower, peopleById: peopleById)
            for face in backendFaces {
                badges.insert(.person)
                let isDuplicate = matchedFaces.contains { existing in
                    existing.id == face.id || Self.isNearlySameRect(existing.normalizedRect, face.normalizedRect)
                }
                if !isDuplicate { matchedFaces.append(face) }
                if !pillParts.contains(face.name) { pillParts.append(face.name) }
            }
            if matchedFaces.isEmpty && matchesBackendPersonSignals(signals: signals, lowerQuery: lower) {
                badges.insert(.person)
                if !pillParts.contains(rawQuery) { pillParts.append(rawQuery) }
            }
        }

        // 3. YOLOX 物体检测精确坐标匹配 + SigLIP2 开放语义召回标记
        if scope == .all || scope == .object || scope == .semantic {
            let backendObjects = extractMatchedBackendObjects(from: signals, asset: asset, lowerQuery: lower)
            if !backendObjects.isEmpty {
                badges.insert(.object)
                matchedObjects = backendObjects
                for obj in backendObjects where !pillParts.contains(obj.label) { pillParts.append(obj.label) }
            } else if matchesBackendSceneTag(signals: signals, lowerQuery: lower) {
                badges.insert(.object)
                if !pillParts.contains(rawQuery) { pillParts.append(rawQuery) }
            }
            let meta = searchHighlightState.matchMetaByAssetId[asset.assetId] ?? asset.matchMeta
            let isTrueSemantic = (meta?.channels.contains("semantic") == true || meta?.channels.contains("personal") == true)
                || (meta == nil && searchHighlightState.semanticMatchedAssetIds.contains(asset.assetId))
            if isTrueSemantic {
                badges.insert(.semantic)
                if pillParts.isEmpty { pillParts.append("\(meta?.primaryChannel == "personal" ? "偏好" : "语义") · \(rawQuery)") }
            } else if let primary = meta?.primaryChannel, pillParts.isEmpty {
                if primary == "person" { badges.insert(.person); pillParts.append("人物 · \(rawQuery)") }
                else if primary == "camera" || primary == "date" { badges.insert(.metadata); pillParts.append("参数 · \(rawQuery)") }
                else if primary == "user_tag" { badges.insert(.object); pillParts.append("标签 · \(rawQuery)") }
            }
        }

        // 包 D 9.4：消费搜视频直出的 `matched_segment`，免二次请求直接展示精准跳转时间戳角标
        if asset.mediaKind == .video,
           let directSeg = asset.videoSearchJumps.first ?? daemonBridge.matchedVideoSegmentsByAssetId[asset.assetId],
           directSeg.isValidJump(durationMs: asset.durationMs) {
            let ts = VideoTimelineSegmentPresentation.formatTimestamp(ms: directSeg.jumpMs)
            let prefix: String = {
                switch directSeg.source {
                case "asr_transcript": return "字幕"
                case "video_ocr_object": return "画面"
                default: return "语义"
                }
            }()
            let tag = "\(prefix) · \(ts)"
            if !pillParts.contains(where: { $0.contains(ts) }) {
                pillParts.insert(tag, at: 0)
            }
            badges.insert(directSeg.source == "asr_transcript" ? .ocrText : .semantic)
        }

        // 4. 文件名/媒体类型/来源与收藏图标匹配
        if scope == .filename {
            if asset.primaryFilename.lowercased().contains(lower) {
                badges.insert(.metadata)
                pillParts.append(asset.primaryFilename)
            }
        } else if scope == .all {
            let ext = ThumbnailCache.fastLowercasedExtension(of: asset.primaryFilename)
            let isRaw = Self.rawExtensions.contains(ext)

            if asset.mediaKind == .livePhoto && (lower.contains("实况") || lower.contains("live")) { badges.insert(.livePhoto) }
            if asset.mediaKind == .video && (lower.contains("视频") || lower.contains("video")) { badges.insert(.video) }
            if isRaw && (lower.contains("raw") || ext.contains(lower)) { badges.insert(.raw) }
            if (asset.aiProvenanceKind == .aiGenerated || asset.aiProvenanceKind == .aiAssisted)
                && (lower.contains("ai") || asset.aiProvenanceKind.displayName.lowercased().contains(lower)) {
                badges.insert(.ai)
            }
            if asset.isFavorite && (lower.contains("收藏") || lower == "fav" || lower.contains("favorite")) { badges.insert(.favorite) }
            if !asset.isOnline && (lower.contains("离线") || lower.contains("offline")) { badges.insert(.offline) }
            let terms = LocationGeoService.extractSearchTerms(from: lower)
            let locLower = asset.locationLabel?.lowercased() ?? ""
            let locAliases = asset.locationLabel.map { LocationGeoService.searchableAliases(forLocationLabel: $0).lowercased() } ?? ""
            let metaMatched = terms.contains { term in
                asset.primaryFilename.lowercased().contains(term)
                    || (asset.displayCamera?.lowercased().contains(term) == true)
                    || locLower.contains(term)
                    || locAliases.contains(term)
            }
            if metaMatched {
                badges.insert(.metadata)
                if let loc = asset.locationLabel,
                   terms.contains(where: { locLower.contains($0) || locAliases.contains($0) }) {
                    pillParts.append(LocationGeoService.shortPlaceName(from: loc))
                }
            }
        }

        return AssetSearchMatch(
            query: rawQuery,
            matchedTextBlocks: matchedBlocks,
            matchedFaces: matchedFaces,
            matchedObjects: matchedObjects,
            matchedBadges: badges,
            highlightPillText: pillParts.first
        )
    }

    // MARK: - 后端 RPC 信号坐标解析（所有坐标均为左上角原点归一化 0...1）

    private func effectiveSignals(for asset: AssetSummary, overrideSignals: [AssetSignal]?) -> [AssetSignal] {
        let primary = overrideSignals ?? selectionState.validDetail(for: asset.assetId)?.signals ?? []
        let fallback = asset.signals ?? []
        if primary.isEmpty { return fallback }
        if fallback.isEmpty { return primary }

        var merged = primary
        var seenKeys = Set(primary.map { $0.signalId ?? "\($0.signalType)::\($0.extractorName)" })
        for sig in fallback {
            let key = sig.signalId ?? "\(sig.signalType)::\(sig.extractorName)"
            if seenKeys.insert(key).inserted {
                merged.append(sig)
            }
        }
        return merged
    }

    private func matchesBackendOCR(signals: [AssetSignal], asset: AssetSummary, lowerQuery lower: String) -> Bool {
        if signals.contains(where: {
            ($0.signalType == "ocr_text" || $0.extractorName == "potags_video_asr")
                && ($0.textSummary?.lowercased().contains(lower) == true)
        }) {
            return true
        }
        return extractBackendOCRBlocks(from: signals, asset: asset).contains { $0.text.lowercased().contains(lower) }
    }

    private func matchesBackendPersonSignals(signals: [AssetSignal], lowerQuery lower: String) -> Bool {
        let isGeneric = Self.genericFaceQueries.contains(lower)
        return signals.contains { signal in
            if signal.signalType == "person_tag" {
                if signal.textSummary?.lowercased().contains(lower) == true { return true }
                let names = signal.payloadJson?.objectValue?["names"]?.arrayValue?.compactMap(\.stringValue) ?? []
                return isGeneric ? !names.isEmpty : names.contains { $0.lowercased().contains(lower) }
            }
            if signal.signalType == "face_summary" {
                return signal.textSummary?.lowercased().contains(lower) == true
            }
            return false
        }
    }

    private func matchesBackendSceneTag(signals: [AssetSignal], lowerQuery lower: String) -> Bool {
        signals.contains { signal in
            guard signal.signalType == "scene_tag" else { return false }
            if signal.textSummary?.lowercased().contains(lower) == true { return true }
            let tags = signal.payloadJson?.objectValue?["tags"]?.arrayValue?.compactMap(\.stringValue) ?? []
            return tags.contains { Self.matchesObjectLabel($0, lowerQuery: lower) }
        }
    }

    private func extractBackendOCRBlocks(from signals: [AssetSignal], asset: AssetSummary) -> [VisionTextBlock] {
        var blocks: [VisionTextBlock] = []
        for (sigIndex, signal) in signals.enumerated() where signal.signalType == "ocr_text" {
            guard let lines = signal.payloadJson?.objectValue?["lines"]?.arrayValue else { continue }
            for (index, item) in lines.enumerated() {
                guard let obj = item.objectValue,
                      let rawText = obj["text"]?.stringValue else { continue }
                let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty,
                      let rect = Self.parseNormalizedBox(obj["box"], asset: asset) else { continue }
                let confidence = Self.jsonDouble(obj["confidence"]) ?? signal.confidence ?? 0.85
                blocks.append(
                    VisionTextBlock(
                        id: "\(asset.assetId)-rpc-ocr-\(sigIndex)-\(index)",
                        text: text,
                        confidence: confidence,
                        normalizedRect: rect
                    )
                )
            }
        }
        return blocks
    }

    private func extractMatchedBackendFaces(
        from signals: [AssetSignal],
        asset: AssetSummary,
        lowerQuery lower: String,
        peopleById: [String: String]
    ) -> [SearchMatchedFace] {
        let isGenericFaceQuery = Self.genericFaceQueries.contains(lower)
        var results: [SearchMatchedFace] = []

        for (sigIndex, signal) in signals.enumerated() where signal.signalType == "face_summary" {
            guard let faces = signal.payloadJson?.objectValue?["faces"]?.arrayValue else { continue }
            for (index, item) in faces.enumerated() {
                guard let obj = item.objectValue,
                      let rect = Self.parseNormalizedBox(obj["box"], asset: asset) else { continue }
                let identityId = obj["identity_id"]?.stringValue
                let rawDisplayName = obj["display_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedName: String?
                if let rawDisplayName, !rawDisplayName.isEmpty {
                    resolvedName = rawDisplayName
                } else if let identityId, let knownName = peopleById[identityId], !knownName.isEmpty {
                    resolvedName = knownName
                } else {
                    resolvedName = nil
                }

                let nameMatched = resolvedName?.lowercased().contains(lower) == true
                guard nameMatched || isGenericFaceQuery else { continue }

                let ordinal = Self.jsonDouble(obj["ordinal"]).map { Int($0) } ?? index
                let faceId = identityId.map { "\($0)-\(asset.assetId)-\(ordinal)" }
                    ?? "\(asset.assetId)-rpc-face-\(sigIndex)-\(ordinal)"
                results.append(
                    SearchMatchedFace(
                        id: faceId,
                        name: resolvedName ?? "人脸",
                        normalizedRect: rect
                    )
                )
            }
        }
        return results
    }

    private func extractMatchedBackendObjects(
        from signals: [AssetSignal],
        asset: AssetSummary,
        lowerQuery lower: String
    ) -> [SearchMatchedObject] {
        var results: [SearchMatchedObject] = []
        for (sigIndex, signal) in signals.enumerated() where signal.signalType == "exif_extended" {
            guard let detections = signal.payloadJson?.objectValue?["detections"]?.arrayValue else { continue }
            for (index, item) in detections.enumerated() {
                guard let obj = item.objectValue,
                      let rawLabel = obj["label"]?.stringValue else { continue }
                let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !label.isEmpty,
                      Self.matchesObjectLabel(label, lowerQuery: lower),
                      let rect = Self.parseNormalizedBox(obj["box"], asset: asset) else { continue }
                let confidence = Self.jsonDouble(obj["confidence"]) ?? signal.confidence ?? 0.5
                results.append(
                    SearchMatchedObject(
                        id: "\(asset.assetId)-rpc-obj-\(sigIndex)-\(index)-\(label.lowercased())",
                        label: label,
                        confidence: confidence,
                        normalizedRect: rect
                    )
                )
            }
        }
        return results
    }

    private static func jsonDouble(_ value: JSONValue?) -> Double? {
        guard let value else { return nil }
        switch value {
        case .number(let n): return n
        case .string(let s): return Double(s)
        default: return nil
        }
    }
    private static func isNearlySameRect(_ lhs: FaceNormalizedRect, _ rhs: FaceNormalizedRect) -> Bool {
        abs(lhs.x - rhs.x) < 0.02 && abs(lhs.y - rhs.y) < 0.02 && abs(lhs.width - rhs.width) < 0.02 && abs(lhs.height - rhs.height) < 0.02
    }

    private static func parseNormalizedBox(_ value: JSONValue?, asset: AssetSummary) -> FaceNormalizedRect? {
        guard let dict = value?.objectValue,
              var x = jsonDouble(dict["x"]),
              var y = jsonDouble(dict["y"]),
              var width = jsonDouble(dict["width"]),
              var height = jsonDouble(dict["height"]),
              x.isFinite, y.isFinite, width.isFinite, height.isFinite,
              width > 0, height > 0 else {
            return nil
        }

        // 防御性兼容：后端 OCR / YuNet / YOLOX 均为左上角归一化 0...1 坐标；若外部信号意外写入像素值则按原图尺寸归一化
        if max(x, y, width, height) > 1.5,
           let imgW = asset.width, let imgH = asset.height, imgW > 0, imgH > 0 {
            x /= Double(imgW)
            y /= Double(imgH)
            width /= Double(imgW)
            height /= Double(imgH)
        }

        let clampedX = min(max(x, 0.0), 1.0)
        let clampedY = min(max(y, 0.0), 1.0)
        let clampedW = min(max(width, 0.0), 1.0 - clampedX)
        let clampedH = min(max(height, 0.0), 1.0 - clampedY)
        guard clampedW > 0.001, clampedH > 0.001 else { return nil }
        return FaceNormalizedRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH)
    }

    private static func matchesObjectLabel(_ label: String, lowerQuery lower: String) -> Bool {
        SearchObjectAliases.matches(label, lowerQuery: lower)
    }

    private static let rawExtensions: Set<String> = [
        "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef", "srw"
    ]

    private static let genericFaceQueries: Set<String> = [
        "人脸", "人物", "人像", "face", "faces", "portrait"
    ]
}
