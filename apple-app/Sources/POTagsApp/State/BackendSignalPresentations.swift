import Foundation
import POTagsCore

/// 画质评估与美学评分预解析展示模型（对应 `quality_score` + `aesthetic_score` + `semantic_embedding`）
public struct QualityScorePresentation: Equatable, Sendable {
    public let sharpnessScore: Double?
    public let exposureScore: Double?
    public let overallScore: Double?
    public let isBlurry: Bool
    public let isLowQuality: Bool
    public let blurReason: String
    public let aestheticScore: Double?
    public let isUtility: Bool
    public let hasSemanticIndex: Bool
    public let semanticModel: String?
    public let semanticDim: Int?
    public let hasQualitySignal: Bool
    public let hasAestheticSignal: Bool

    public var shouldDisplayCard: Bool {
        hasQualitySignal || hasAestheticSignal
    }

    public var clarityLabel: String {
        switch blurReason.lowercased() {
        case "overexposed":
            return "过曝"
        case "underexposed":
            return "欠曝"
        case "motion_or_defocus":
            return "画面模糊"
        default:
            return isBlurry ? "画面模糊" : "清晰"
        }
    }

    public var sharpnessDisplay: String? {
        guard let sharpnessScore else { return nil }
        if sharpnessScore >= 0, sharpnessScore <= 1.0 {
            return "\(Int((sharpnessScore * 100).rounded()))%"
        }
        return String(format: "%.1f", sharpnessScore)
    }

    public var exposureDisplay: String? {
        guard let exposureScore else { return nil }
        let clamped = min(max(exposureScore, 0), 1)
        return "\(Int((clamped * 100).rounded()))%"
    }

    public var overallDisplay: String? {
        guard let overallScore else { return nil }
        let clamped = min(max(overallScore, 0), 1)
        return "\(Int((clamped * 100).rounded()))%"
    }

    public var aestheticDisplay: String? {
        guard let aestheticScore else { return nil }
        let formatted = String(format: "%.2f", aestheticScore)
        return isUtility ? "\(formatted) · 实用图" : formatted
    }

    public var semanticIndexDisplay: String {
        guard hasSemanticIndex else { return "未建立" }
        if let model = semanticModel?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
            let shortName = model.lowercased().contains("siglip") ? "SigLIP2" : model
            return "已建立 · \(shortName)"
        }
        return "已建立 · SigLIP2"
    }
}

/// 重复与近似连拍分组预解析展示模型（对应 `phash` 信号）
public struct DuplicateGroupPresentation: Equatable, Sendable {
    public let isDuplicate: Bool
    public let groupId: String?
    public let duplicateKind: String?
    public let similarity: Double?
    public let groupSize: Int?
    public let recommendedKeep: Bool
    public let keepReason: String?

    public var kindLabel: String {
        duplicateKind == "exact" ? "主文件相同" : "相似画面"
    }

    public var similarityDisplay: String? {
        guard let similarity else { return nil }
        let percent = similarity <= 1.0 ? similarity * 100.0 : similarity
        return String(format: "%.1f%%", min(max(percent, 0), 100))
    }

    public var groupSizeDisplay: String? {
        guard let groupSize, groupSize > 0 else { return nil }
        return "\(groupSize) 张"
    }

    public var keepReasonDisplay: String? {
        guard let raw = keepReason?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        switch raw.lowercased() {
        case "highest_resolution":
            return "分辨率最高"
        case "highest_quality":
            return "综合画质最佳"
        case "sharpest":
            return "画面最清晰"
        case "largest_file":
            return "文件最完整"
        case "earliest":
            return "拍摄时间最早"
        default:
            return raw
        }
    }
}

/// YOLOX 物体检测胶囊标签（支持后端 `label_zh` 双语中文名，去重后按置信度降序排列）
public struct ObjectDetectionTag: Equatable, Sendable, Identifiable, Hashable {
    public let label: String
    public let labelZh: String?
    public let confidence: Double

    public var id: String { label.lowercased() }

    public var displayLabel: String {
        if let zh = labelZh?.trimmingCharacters(in: .whitespacesAndNewlines), !zh.isEmpty {
            return zh
        }
        return SearchObjectAliases.primaryChineseName(for: label) ?? label
    }

    public var confidencePercent: Int {
        Int((min(max(confidence, 0), 1) * 100).rounded())
    }

    public init(label: String, labelZh: String? = nil, confidence: Double) {
        self.label = label
        self.labelZh = labelZh
        self.confidence = confidence
    }
}

/// SigLIP2 零样本中文自动标签或个人概念原型标签（来自 `potags_auto_tags`）
public struct AutoTagItem: Equatable, Sendable, Identifiable, Hashable {
    public let tag: String
    public let category: String
    public let score: Double
    public let source: String

    public var id: String { tag }
    public var isPersonalPrototype: Bool { source == "personal_prototype" }

    public init(tag: String, category: String, score: Double, source: String) {
        self.tag = tag
        self.category = category
        self.score = score
        self.source = source
    }
}

/// 用户手动标签、否决纠错与可检索备注（来自 `user_tags`）
public struct UserTagsPresentation: Equatable, Sendable {
    public let tags: [String]
    public let rejectedTags: [String]
    public let note: String

    public init(tags: [String] = [], rejectedTags: [String] = [], note: String = "") {
        self.tags = tags
        self.rejectedTags = rejectedTags
        self.note = note
    }
}

/// 个人概念原型学习返回的视觉相似推荐照片
public struct SuggestedConceptMatch: Equatable, Sendable, Identifiable, Hashable {
    public let tag: String
    public let daemonAssetId: String
    public let localAssetId: String?
    public let primaryFilename: String
    public let similarity: Double

    public var id: String { "\(tag)::\(daemonAssetId)" }
    public var similarityPercent: Int { Int((min(max(similarity, 0), 1) * 100).rounded()) }

    public init(tag: String, daemonAssetId: String, localAssetId: String?, primaryFilename: String, similarity: Double) {
        self.tag = tag
        self.daemonAssetId = daemonAssetId
        self.localAssetId = localAssetId
        self.primaryFilename = primaryFilename
        self.similarity = similarity
    }
}

/// 重复照片分组对比视图数据模型（按 `phash.group_id` 聚组，置顶推荐保留项）
public struct DuplicateGroupMember: Identifiable, Equatable, Sendable {
    public let gridItem: AssetGridItem
    public let asset: AssetSummary
    public let recommendedKeep: Bool
    public let keepReasonDisplay: String?
    public let similarity: Double?

    public var id: String { gridItem.assetId }
}

public struct DuplicateGroupBucket: Identifiable, Equatable, Sendable {
    public let groupId: String
    public let kindLabel: String
    public let maxSimilarity: Double?
    public let members: [DuplicateGroupMember]

    public var id: String { groupId }

    public var similarityDisplay: String? {
        guard let maxSimilarity else { return nil }
        let pct = maxSimilarity <= 1.0 ? maxSimilarity * 100.0 : maxSimilarity
        return String(format: "%.1f%%", min(max(pct, 0), 100))
    }

    public var nonRecommendedIds: [String] {
        DuplicateReview.candidates(in: members.map(\.asset))
    }

    public static func build(from assets: [AssetSummary], gridItems: [AssetGridItem]) -> [DuplicateGroupBucket] {
        guard assets.count == gridItems.count, !assets.isEmpty else { return [] }
        var grouped: [String: (kind: String, maxSim: Double?, members: [DuplicateGroupMember])] = [:]
        var groupOrder: [String] = []

        for (idx, asset) in assets.enumerated() {
            let item = gridItems[idx]
            guard item.assetId == asset.assetId else { continue }
            let phashObj = asset.signals?.first(where: { $0.signalType == "phash" })?.payloadJson?.objectValue
            let gid = phashObj?["group_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let localGroupId = (gid?.isEmpty == false) ? gid! : "solo-\(asset.assetId)"
            // Group IDs are generated independently in every attached library.
            let effectiveGroupId = "\(asset.originLibraryId.utf8.count):\(asset.originLibraryId):\(localGroupId)"
            let info = DuplicateGroupPresentation(
                isDuplicate: phashObj?["is_duplicate"]?.boolValue ?? true,
                groupId: effectiveGroupId,
                duplicateKind: DuplicateReview.kind(of: phashObj),
                similarity: phashObj?["similarity"]?.numberValue,
                groupSize: phashObj?["group_size"]?.intValue,
                recommendedKeep: phashObj?["recommended_keep"]?.boolValue ?? false,
                keepReason: phashObj?["keep_reason"]?.stringValue
            )
            let member = DuplicateGroupMember(
                gridItem: item,
                asset: asset,
                recommendedKeep: info.recommendedKeep,
                keepReasonDisplay: info.keepReasonDisplay,
                similarity: info.similarity
            )
            if var existing = grouped[effectiveGroupId] {
                if let s = info.similarity {
                    existing.maxSim = max(existing.maxSim ?? 0, s)
                }
                if info.duplicateKind != "exact" {
                    existing.kind = info.kindLabel
                }
                existing.members.append(member)
                grouped[effectiveGroupId] = existing
            } else {
                groupOrder.append(effectiveGroupId)
                grouped[effectiveGroupId] = (info.kindLabel, info.similarity, [member])
            }
        }

        return groupOrder.compactMap { gid -> DuplicateGroupBucket? in
            guard let entry = grouped[gid], entry.members.count >= 2 else { return nil }
            let sortedMembers = entry.members.sorted { lhs, rhs in
                if lhs.recommendedKeep != rhs.recommendedKeep { return lhs.recommendedKeep }
                return (lhs.asset.totalByteSize) > (rhs.asset.totalByteSize)
            }
            return DuplicateGroupBucket(
                groupId: gid,
                kindLabel: entry.kind,
                maxSimilarity: entry.maxSim,
                members: sortedMembers
            )
        }.sorted { lhs, rhs in
            if lhs.members.count != rhs.members.count { return lhs.members.count > rhs.members.count }
            return (lhs.maxSimilarity ?? 0) > (rhs.maxSimilarity ?? 0)
        }
    }
}

/// 后端多模态分析信号聚合展示模型（画质 / 重复组 / YOLOX 双语物体 / SigLIP2 自动标签 / 用户个人概念标签 / 人脸身份）
public struct BackendAnalysisPresentation: Equatable, Sendable {
    public let quality: QualityScorePresentation?
    public let duplicate: DuplicateGroupPresentation?
    public let objectTags: [ObjectDetectionTag]
    public let autoTags: [AutoTagItem]
    public let userTags: UserTagsPresentation
    public let hasSemanticIndex: Bool
    public let semanticModel: String?
    public let semanticDim: Int?
    public let faceNames: [String]
    public let mergedPersonNames: [String]

    public var shouldDisplayObjectsCard: Bool {
        !objectTags.isEmpty || (hasSemanticIndex && quality?.shouldDisplayCard != true)
    }

    public init(asset: AssetSummary, detail: AssetsDetailResult?) {
        let validDetail = (detail?.asset.assetId == asset.assetId) ? detail : nil
        let signals = validDetail?.signals ?? asset.signals ?? []

        // 1. 语义向量索引（semantic_embedding）
        let semanticSig = signals.first(where: { $0.signalType == "semantic_embedding" })
        let semanticObj = semanticSig?.payloadJson?.objectValue
        let semModel = semanticObj?["model"]?.stringValue
        let semDim = semanticObj?["dim"]?.intValue
        let hasSem = semanticSig != nil
        self.hasSemanticIndex = hasSem
        self.semanticModel = semModel
        self.semanticDim = semDim

        // 2. 画质与美学评估（quality_score + aesthetic_score）
        let qualitySig = signals.first(where: { $0.signalType == "quality_score" })
        let aestheticSig = signals.first(where: { $0.signalType == "aesthetic_score" })
        if qualitySig != nil || aestheticSig != nil {
            let qObj = qualitySig?.payloadJson?.objectValue
            let aObj = aestheticSig?.payloadJson?.objectValue
            self.quality = QualityScorePresentation(
                sharpnessScore: qObj?["sharpness_score"]?.numberValue,
                exposureScore: qObj?["exposure_score"]?.numberValue,
                overallScore: qObj?["overall_score"]?.numberValue,
                isBlurry: qObj?["is_blurry"]?.boolValue ?? false,
                isLowQuality: qObj?["is_low_quality"]?.boolValue ?? false,
                blurReason: qObj?["blur_reason"]?.stringValue ?? "none",
                aestheticScore: aObj?["overall_score"]?.numberValue,
                isUtility: aObj?["is_utility"]?.boolValue ?? false,
                hasSemanticIndex: hasSem,
                semanticModel: semModel,
                semanticDim: semDim,
                hasQualitySignal: qualitySig != nil,
                hasAestheticSignal: aestheticSig != nil
            )
        } else {
            self.quality = nil
        }

        // 3. 感知哈希重复分组（phash）
        if let phashObj = signals.first(where: { $0.signalType == "phash" })?.payloadJson?.objectValue {
            self.duplicate = DuplicateGroupPresentation(
                isDuplicate: phashObj["is_duplicate"]?.boolValue ?? false,
                groupId: phashObj["group_id"]?.stringValue,
                duplicateKind: DuplicateReview.kind(of: phashObj),
                similarity: phashObj["similarity"]?.numberValue,
                groupSize: phashObj["group_size"]?.intValue,
                recommendedKeep: phashObj["recommended_keep"]?.boolValue ?? false,
                keepReason: phashObj["keep_reason"]?.stringValue
            )
        } else {
            self.duplicate = nil
        }

        // 4. YOLOX 双语物体检测（exif_extended / opencv_zoo_yolox_s）
        var bestByLabel: [String: ObjectDetectionTag] = [:]
        for signal in signals where signal.signalType == "exif_extended" {
            let detections = signal.payloadJson?.objectValue?["detections"]?.arrayValue
            guard signal.extractorName == "opencv_zoo_yolox_s" || detections != nil else { continue }
            for entry in detections ?? [] {
                guard let obj = entry.objectValue,
                      let rawLabel = obj["label"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawLabel.isEmpty
                else { continue }
                let labelZh = obj["label_zh"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let confidence = obj["confidence"]?.numberValue ?? 0
                let key = rawLabel.lowercased()
                if let existing = bestByLabel[key], existing.confidence >= confidence {
                    continue
                }
                bestByLabel[key] = ObjectDetectionTag(label: rawLabel, labelZh: labelZh, confidence: confidence)
            }
        }
        self.objectTags = bestByLabel.values.sorted { lhs, rhs in
            if lhs.confidence != rhs.confidence {
                return lhs.confidence > rhs.confidence
            }
            return lhs.displayLabel.localizedStandardCompare(rhs.displayLabel) == .orderedAscending
        }

        // 4b. 用户自定义标签、否决列表与个人备注（user_tags）
        let userTagObj = signals.first(where: { $0.extractorName == "user_tags" })?.payloadJson?.objectValue
        let userPosTags = Self.deduplicatedPreservingOrder(
            (userTagObj?["tags"]?.arrayValue?.compactMap(\.stringValue) ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        let userRejectedTags = Self.deduplicatedPreservingOrder(
            (userTagObj?["rejected_tags"]?.arrayValue?.compactMap(\.stringValue) ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )
        let userNote = userTagObj?["note"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.userTags = UserTagsPresentation(tags: userPosTags, rejectedTags: userRejectedTags, note: userNote)

        // 4c. SigLIP2 零样本中文自动标签与个人原型自动标签（potags_auto_tags，过滤已否决与已手贴项）
        let excludedAuto = Set(userPosTags).union(userRejectedTags)
        var parsedAuto: [AutoTagItem] = []
        var seenAuto: Set<String> = []
        for signal in signals where signal.extractorName == "potags_auto_tags" {
            let tagEntries = signal.payloadJson?.objectValue?["tags"]?.arrayValue ?? []
            for entry in tagEntries {
                guard let obj = entry.objectValue,
                      let tagName = obj["tag"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !tagName.isEmpty,
                      !excludedAuto.contains(tagName),
                      seenAuto.insert(tagName).inserted
                else { continue }
                parsedAuto.append(
                    AutoTagItem(
                        tag: tagName,
                        category: obj["category"]?.stringValue ?? "scene",
                        score: obj["score"]?.numberValue ?? 0,
                        source: obj["source"]?.stringValue ?? "siglip2_zeroshot"
                    )
                )
            }
        }
        self.autoTags = parsedAuto

        // 5. 人物名称去重合并（person_tag + face_summary）
        let personTagNames = signals
            .filter { $0.signalType == "person_tag" }
            .flatMap { $0.payloadJson?.objectValue?["names"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let extractedFaceNames = signals
            .filter { $0.signalType == "face_summary" }
            .flatMap { $0.payloadJson?.objectValue?["faces"]?.arrayValue ?? [] }
            .compactMap { $0.objectValue?["display_name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        self.faceNames = Self.deduplicatedPreservingOrder(extractedFaceNames)
        self.mergedPersonNames = Self.deduplicatedPreservingOrder(personTagNames + extractedFaceNames)
    }

    private static func deduplicatedPreservingOrder(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for item in items where seen.insert(item).inserted {
            result.append(item)
        }
        return result
    }
}

private extension JSONValue {
    var numberValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        if case .number(let value) = self { return Int(value.rounded()) }
        return nil
    }
}
