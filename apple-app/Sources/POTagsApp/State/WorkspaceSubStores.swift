import Foundation
import SwiftUI
import POTagsCore

public enum SidebarDestination: Hashable, Sendable {
    case allPhotos
    case people
    case person(String)
    case places
    case album(String)
    case vault
    case backgroundTasks
}

public enum QuickFilterKind: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case cameraOriginal = "相机"
    case aiGenerated = "AI"
    case offline = "离线"

    public var id: String { rawValue }
}

public struct CapabilityPackOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let sizeLabel: String
    public var isSelected: Bool
}

public enum AppLaunchPhase: Equatable, Sendable {
    case onboarding
    case libraryManager
    case scanning
    case workspace
}

public enum GridMediaTypeFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部类型"
    case photo = "照片"
    case video = "视频"
    case livePhoto = "实况照片"
    case raw = "RAW"

    public var id: String { rawValue }
}

public struct GridFilterCriteria: Equatable, Sendable {
    public var mediaType: GridMediaTypeFilter = .all
    public var source: QuickFilterKind = .all
    public var favoritesOnly: Bool = false
    public var hasTextOnly: Bool = false

    public init() {}

    public var isActive: Bool {
        mediaType != .all || source != .all || favoritesOnly || hasTextOnly
    }

    public mutating func reset() {
        mediaType = .all
        source = .all
        favoritesOnly = false
        hasTextOnly = false
    }
}

/// 照片墙轻量只读投影模型：
/// 仅包含网格单元渲染所需字段，评分/OCR/详情变化绝不触发 `ForEach(store.gridItems)` 重算。
public struct AssetGridItem: Identifiable, Equatable, Sendable {
    private static let rawExtensions: Set<String> = [
        "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef", "srw"
    ]

    public let assetId: String
    public let filePath: String?
    public let thumbnailPath: String?
    public let mediaKind: MediaKind
    public let durationMs: Int?
    public let isOnline: Bool
    public var isFavorite: Bool
    public let isRaw: Bool
    public let aiProvenanceKind: AIProvenanceKind
    public var isSensitiveBlurred: Bool

    public var id: String { assetId }

    public init(asset: AssetSummary, filePath: String?, previewDirectory: String? = nil) {
        self.thumbnailPath = previewDirectory.flatMap {
            DaemonLibraryBinding.thumbnailPath(relativePath: asset.thumbRelPath, directory: $0)
        }
        self.assetId = asset.assetId
        self.filePath = filePath
        self.mediaKind = asset.mediaKind
        self.durationMs = asset.durationMs
        self.isOnline = asset.isOnline
        self.isFavorite = asset.isFavorite
        let ext = ThumbnailCache.fastLowercasedExtension(of: asset.primaryFilename)
        self.isRaw = Self.rawExtensions.contains(ext)
        self.aiProvenanceKind = asset.aiProvenanceKind
        self.isSensitiveBlurred = PrivacyGuardPresentation.requiresSensitiveBlur(for: asset)
    }
}

/// AI 来源与 C2PA 内容凭证预解析模型（同时兼容本地原型探针与 Rust `c2pa-rs` 后端信号）
public struct AIProvenancePresentation: Equatable, Sendable {
    public let kind: AIProvenanceKind
    public let generator: String?
    public let modelName: String?
    public let software: String?
    public let claimGenerator: String?
    public let hasC2PA: Bool
    public let c2paValidationState: String?
    public let summary: String?
    public let confidence: Double?

    public var shouldDisplayCard: Bool {
        kind == .aiGenerated || kind == .aiAssisted || kind == .c2paVerified
            || generator != nil || modelName != nil || hasC2PA || claimGenerator != nil
    }
}

/// 检视器预解析展示模型：彻底把 `payloadJson` 拆包逻辑从 SwiftUI View 中剥离
public struct AssetDetailPresentation: Equatable, Sendable {
    public let assetId: String
    public let personNames: [String]
    public let sceneTags: [String]
    public let ocrText: String?
    public let aiProvenance: AIProvenancePresentation
    public let files: [FileInstance]

    public init(asset: AssetSummary, detail: AssetsDetailResult?) {
        self.assetId = asset.assetId
        let validDetail = (detail?.asset.assetId == asset.assetId) ? detail : nil
        let signals = validDetail?.signals ?? asset.signals ?? []
        self.personNames = signals
            .filter { $0.signalType == "person_tag" }
            .flatMap { $0.payloadJson?.objectValue?["names"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
        self.sceneTags = signals
            .filter { $0.signalType == "scene_tag" }
            .flatMap { $0.payloadJson?.objectValue?["tags"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
        let rawOCR = signals.first(where: { $0.signalType == "ocr_text" })?.textSummary?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.ocrText = (rawOCR?.isEmpty == false && rawOCR != "未识别到文字") ? rawOCR : nil

        let aiSig = signals.first(where: { $0.signalType == "ai_provenance" })
        let c2paSig = signals.first(where: { $0.signalType == "c2pa_manifest" })
        let aiObj = aiSig?.payloadJson?.objectValue
        let c2paObj = c2paSig?.payloadJson?.objectValue

        let generator = aiObj?["generator"]?.stringValue
            ?? aiObj?["provider"]?.stringValue
        let modelName = aiObj?["model_name"]?.stringValue
            ?? aiObj?["model"]?.stringValue
        let software = aiObj?["software"]?.stringValue
        let claimGen = c2paObj?["claim_generator"]?.stringValue
            ?? aiObj?["claim_generator"]?.stringValue
        let hasC2PA = (c2paObj?["has_manifest"]?.boolValue == true)
            || (c2paObj?["has_c2pa"]?.boolValue == true)
            || (aiObj?["has_c2pa"]?.boolValue == true)
            || (c2paSig != nil)
        let validation = c2paObj?["validation_state"]?.stringValue
            ?? aiObj?["validation_state"]?.stringValue
        let summary = aiSig?.textSummary ?? c2paSig?.textSummary
        let confidence = aiSig?.confidence ?? c2paSig?.confidence

        self.aiProvenance = AIProvenancePresentation(
            kind: asset.aiProvenanceKind,
            generator: generator,
            modelName: modelName,
            software: software,
            claimGenerator: claimGen,
            hasC2PA: hasC2PA,
            c2paValidationState: validation,
            summary: summary,
            confidence: confidence
        )
        self.files = validDetail?.files ?? asset.files ?? []
    }
}

/// 隔离的多选与检视器详情状态（默认不进入多选模式，不自动勾选，点击选图仅刷新叶节点选中环）
@MainActor
@Observable
public final class SelectionState {
    public var isMultiSelectMode: Bool = false
    public var selectedAssetIds: Set<String> = [] {
        didSet { syncSelectionTokens(from: oldValue, to: selectedAssetIds) }
    }
    public var primarySelectedAssetId: String?
    public var anchorAssetId: String?
    public var selectedAssetDetail: AssetsDetailResult?
    public var detailLoadingAssetId: String?
    @ObservationIgnored private var cellTokens: [String: AssetSelectionToken] = [:]
    @ObservationIgnored private var skipNextTokenSync: Bool = false

    public init() {}

    public var selectionCount: Int { selectedAssetIds.count }

    public func isSelected(_ assetId: String) -> Bool {
        selectedAssetIds.contains(assetId)
    }

    /// 返回单格隔离选中令牌（仅当该资产自身选中态翻转时失效，绝不订阅整张 `selectedAssetIds` 集合）
    public func token(for assetId: String) -> AssetSelectionToken {
        if let existing = cellTokens[assetId] {
            return existing
        }
        let created = AssetSelectionToken(isSelected: selectedAssetIds.contains(assetId))
        cellTokens[assetId] = created
        return created
    }

    private func syncSelectionTokens(from oldSet: Set<String>, to newSet: Set<String>) {
        guard !skipNextTokenSync, !cellTokens.isEmpty else { return }
        for removed in oldSet where !newSet.contains(removed) {
            cellTokens[removed]?.isSelected = false
        }
        for added in newSet where !oldSet.contains(added) {
            cellTokens[added]?.isSelected = true
        }
    }

    /// 120Hz 框选增量更新：仅翻转变化项与对应单格令牌，避免 O(N) 全量扫描。
    public func applyMarqueeDelta(added: [String], removed: [String], primaryFallback: String?) {
        guard !added.isEmpty || !removed.isEmpty else { return }
        var next = selectedAssetIds
        for id in removed { next.remove(id) }
        for id in added { next.insert(id) }
        skipNextTokenSync = true
        selectedAssetIds = next
        skipNextTokenSync = false
        if !cellTokens.isEmpty {
            for id in removed { cellTokens[id]?.isSelected = false }
            for id in added { cellTokens[id]?.isSelected = true }
        }
        if let primary = primarySelectedAssetId, next.contains(primary) { return }
        primarySelectedAssetId = primaryFallback ?? next.first
    }

    public func enterMultiSelect() {
        isMultiSelectMode = true
    }

    public func exitMultiSelect() {
        isMultiSelectMode = false
        selectedAssetIds.removeAll()
        anchorAssetId = nil
    }

    /// 聚焦查看单张（如打开检视器或键盘导航），不强行开启多选复选框
    public func focusSingle(_ assetId: String) {
        primarySelectedAssetId = assetId
        anchorAssetId = assetId
    }

    public func selectSingle(_ assetId: String) {
        selectedAssetIds = [assetId]
        primarySelectedAssetId = assetId
        anchorAssetId = assetId
    }

    public func toggle(_ assetId: String) {
        isMultiSelectMode = true
        if selectedAssetIds.contains(assetId) {
            selectedAssetIds.remove(assetId)
            if primarySelectedAssetId == assetId {
                primarySelectedAssetId = selectedAssetIds.first
            }
        } else {
            selectedAssetIds.insert(assetId)
            primarySelectedAssetId = assetId
            anchorAssetId = assetId
        }
    }

    public func selectRange(to targetId: String, orderedIds: [String], indexMap: [String: Int]) {
        isMultiSelectMode = true
        guard let targetIdx = indexMap[targetId] else {
            selectSingle(targetId)
            return
        }
        let anchorIdx = anchorAssetId.flatMap { indexMap[$0] } ?? targetIdx
        let lower = min(anchorIdx, targetIdx)
        let upper = max(anchorIdx, targetIdx)
        selectedAssetIds = Set(orderedIds[lower...upper])
        primarySelectedAssetId = targetId
        if anchorAssetId == nil { anchorAssetId = targetId }
    }

    public func selectAll(orderedIds: [String]) {
        guard !orderedIds.isEmpty else { return }
        isMultiSelectMode = true
        selectedAssetIds = Set(orderedIds)
        if primarySelectedAssetId == nil || !selectedAssetIds.contains(primarySelectedAssetId!) {
            primarySelectedAssetId = orderedIds.first
        }
        anchorAssetId = orderedIds.first
    }

    public func clear() {
        isMultiSelectMode = false
        selectedAssetIds.removeAll()
        primarySelectedAssetId = nil
        anchorAssetId = nil
        selectedAssetDetail = nil
        detailLoadingAssetId = nil
        if cellTokens.count > 1024 {
            cellTokens.removeAll(keepingCapacity: true)
        }
    }

    public func prune(validIds: Set<String>) {
        selectedAssetIds.formIntersection(validIds)
        if cellTokens.count > validIds.count + 256 {
            cellTokens = cellTokens.filter { validIds.contains($0.key) }
        }
        if selectedAssetIds.isEmpty {
            isMultiSelectMode = false
        }
        if let primary = primarySelectedAssetId, !validIds.contains(primary) {
            primarySelectedAssetId = selectedAssetIds.first
            selectedAssetDetail = nil
        }
        if let anchor = anchorAssetId, !validIds.contains(anchor) {
            anchorAssetId = primarySelectedAssetId
        }
    }

    public func validDetail(for assetId: String) -> AssetsDetailResult? {
        guard let detail = selectedAssetDetail, detail.asset.assetId == assetId else { return nil }
        return detail
    }
}

public enum LightboxZoomAction: Equatable, Sendable {
    case zoomIn
    case zoomOut
    case setScale(CGFloat)
    case reset
}

public struct LightboxZoomCommand: Equatable, Sendable {
    public let nonce: Int
    public let action: LightboxZoomAction

    public init(nonce: Int = 0, action: LightboxZoomAction = .reset) {
        self.nonce = nonce
        self.action = action
    }
}

public enum ToastStyle: Equatable, Sendable {
    case standard
    case successCheckmark
    case error
}

/// 隔离的全局浮层提示状态（Toast 显示/消失绝不触发 `NavigationSplitView` 与照片墙重绘；支持成功弹窗顺序队列）
@MainActor
@Observable
public final class ToastState {
    public var message: String?
    public var isError: Bool = false
    public var style: ToastStyle = .standard
    public var nonce: Int = 0

    @ObservationIgnored private var clearTask: Task<Void, Never>?
    @ObservationIgnored private var successQueue: [String] = []
    @ObservationIgnored private var isShowingSuccess: Bool = false

    public init() {}

    public func show(_ message: String, isError: Bool = false) {
        if isShowingSuccess {
            presentImmediate(message, style: isError ? .error : .standard, duration: 2.4, resumeQueue: true)
        } else {
            presentImmediate(message, style: isError ? .error : .standard, duration: 2.6, resumeQueue: false)
        }
    }

    public func showSuccess(_ message: String) {
        if isShowingSuccess {
            if successQueue.last != message && self.message != message {
                successQueue.append(message)
            }
            return
        }
        presentImmediate(message, style: .successCheckmark, duration: 3.0, resumeQueue: true)
    }

    private func presentImmediate(_ message: String, style: ToastStyle, duration: Double, resumeQueue: Bool) {
        clearTask?.cancel()
        isShowingSuccess = (style == .successCheckmark)
        withAnimation(POTagsTheme.springEmerge) {
            self.message = message
            self.isError = (style == .error)
            self.style = style
            self.nonce += 1
        }
        clearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard let self, !Task.isCancelled else { return }
            self.finishCurrentAndAdvance(resumeQueue: resumeQueue)
        }
    }

    private func finishCurrentAndAdvance(resumeQueue: Bool) {
        if resumeQueue, !successQueue.isEmpty {
            let next = successQueue.removeFirst()
            withAnimation(POTagsTheme.springRecede) {
                self.message = nil
            }
            clearTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard let self, !Task.isCancelled else { return }
                self.presentImmediate(next, style: .successCheckmark, duration: 3.0, resumeQueue: true)
            }
            return
        }
        isShowingSuccess = false
        withAnimation(POTagsTheme.springRecede) {
            self.message = nil
        }
    }

    public func dismiss() {
        clearTask?.cancel()
        finishCurrentAndAdvance(resumeQueue: !successQueue.isEmpty)
    }
}

/// 隔离的后台任务与单图 OCR 状态（后台每秒推进绝不牵连照片墙刷新）
@MainActor
@Observable
public final class JobsState {
    @ObservationIgnored var refreshOrder = JobRefreshOrder()
    var pendingJobIDs: Set<String> = []
    var statusUnavailable = false
    public var status: JobsStatusResult = JobsStatusResult(
        globalPolicy: .idleOnly,
        overallProgress: 1.0,
        activeSummary: "已就绪",
        resourceBudget: nil,
        jobs: []
    )
    public var logs: [TaskLogEntry] = []
    public var ocrRunningAssetId: String?
    public var ocrCheckedEmptyAssetIds: Set<String> = []

    public init() {}

    public var runningJob: BackgroundJob? {
        status.jobs.first(where: { $0.status == .running })
    }

    public var hasRunningOrQueuedJobs: Bool {
        status.jobs.contains(where: { $0.status == .running || $0.status == .queued })
    }

    public var hasPausedJobs: Bool {
        status.jobs.contains(where: { $0.status == .paused })
    }

    public var hasFailedJobs: Bool {
        status.jobs.contains(where: { $0.needsAttention })
    }

    public var activeJobCount: Int {
        status.jobs.filter { $0.status == .running || $0.status == .queued }.count
    }

    public func isOCRRunning(for assetId: String) -> Bool {
        ocrRunningAssetId == assetId
    }
}
