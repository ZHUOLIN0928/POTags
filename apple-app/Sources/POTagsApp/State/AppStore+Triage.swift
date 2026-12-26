import Foundation
import SwiftUI
import POTagsCore

public enum TriageVerdict: Equatable, Sendable {
    case undecided
    case kept
    case rejected
}

public struct TriageUndoEntry: Equatable, Sendable {
    public let assetId: String
    public let index: Int
    public let previousVerdict: TriageVerdict
    public let previousFavorite: Bool
    public let previousRating: Int
    public let performedTrashRPC: Bool
}

/// 隔离的极速选片会话状态（仅订阅选片视图自身，不影响后台任务与网格重算）
@MainActor
@Observable
public final class TriageSessionState {
    public var isPresented: Bool = false
    public var sourceTitle: String = "全部照片"
    public var items: [AssetSummary] = []
    public var currentIndex: Int = 0
    public var verdicts: [String: TriageVerdict] = [:]
    public var undoStack: [TriageUndoEntry] = []
    public var isMutatingTrash: Bool = false
    public var usesRPCTrash: Bool = false
    public var hasCompletedReview: Bool = false
    @ObservationIgnored fileprivate var didMutateRemoteLibrary: Bool = false

    public init() {}

    public var currentAsset: AssetSummary? {
        guard currentIndex >= 0, currentIndex < items.count else { return nil }
        return items[currentIndex]
    }

    public var totalCount: Int { items.count }

    public var keptCount: Int {
        verdicts.values.reduce(0) { $0 + ($1 == .kept ? 1 : 0) }
    }

    public var rejectedCount: Int {
        verdicts.values.reduce(0) { $0 + ($1 == .rejected ? 1 : 0) }
    }

    public var undecidedCount: Int {
        max(0, items.count - keptCount - rejectedCount)
    }

    public var decidedCount: Int {
        keptCount + rejectedCount
    }

    public var progressFraction: Double {
        guard !items.isEmpty else { return 0 }
        return Double(decidedCount) / Double(items.count)
    }

    public func verdict(for assetId: String) -> TriageVerdict {
        verdicts[assetId] ?? .undecided
    }

    public func rejectedAssetIds() -> [String] {
        items.filter { verdicts[$0.assetId] == .rejected }.map(\.assetId)
    }

    public func reset() {
        isPresented = false
        sourceTitle = "全部照片"
        items = []
        currentIndex = 0
        verdicts = [:]
        undoStack = []
        isMutatingTrash = false
        usesRPCTrash = false
        hasCompletedReview = false
        didMutateRemoteLibrary = false
    }
}

@MainActor
private enum TriageStateRegistry {
    private final class WeakBox {
        weak var store: AppStore?
        let state: TriageSessionState

        init(store: AppStore, state: TriageSessionState) {
            self.store = store
            self.state = state
        }
    }

    private static var entries: [ObjectIdentifier: WeakBox] = [:]

    static func state(for store: AppStore) -> TriageSessionState {
        let key = ObjectIdentifier(store)
        if let existing = entries[key], existing.store === store {
            return existing.state
        }
        entries = entries.filter { $0.value.store != nil }
        let created = TriageSessionState()
        entries[key] = WeakBox(store: store, state: created)
        return created
    }
}

@MainActor
public extension AppStore {
    var triageState: TriageSessionState {
        TriageStateRegistry.state(for: self)
    }

    func openTriage(
        assets customAssets: [AssetSummary]? = nil,
        title: String? = nil,
        startingAt assetId: String? = nil
    ) {
        let sourceList = (customAssets ?? (assets.isEmpty ? cachedAllAssets : assets))
        let state = triageState
        guard !sourceList.isEmpty else {
            showToast("当前视图没有可筛选的照片", isError: false)
            return
        }

        // 收起其他全屏浮层，保证键盘焦点完全归属选片舞台
        if lightboxAssetId != nil {
            lightboxAssetId = nil
        }
        if isImmersivePreview {
            isImmersivePreview = false
        }
        if showInspector {
            showInspector = false
        }

        state.reset()
        state.items = sourceList
        state.sourceTitle = title ?? currentHeaderTitle
        state.usesRPCTrash = (dataSourceMode == .unixSocketRPC)
        if let assetId, let idx = sourceList.firstIndex(where: { $0.assetId == assetId }) {
            state.currentIndex = idx
        } else if let selectedId = selectionState.primarySelectedAssetId,
                  let idx = sourceList.firstIndex(where: { $0.assetId == selectedId }) {
            state.currentIndex = idx
        } else {
            state.currentIndex = 0
        }

        withAnimation(POTagsTheme.springEmerge) {
            state.isPresented = true
        }
        prewarmTriageNeighbors()
    }

    func closeTriage() {
        let state = triageState
        guard state.isPresented else { return }
        let shouldRefresh = state.didMutateRemoteLibrary
        withAnimation(POTagsTheme.springRecede) {
            state.reset()
        }
        if shouldRefresh {
            Task { [weak self] in
                guard let self else { return }
                await self.refreshAlbumsAndRoots()
                await self.refreshAssets()
            }
        }
    }

    func triageStep(_ delta: Int) {
        let state = triageState
        guard state.isPresented, !state.items.isEmpty else { return }
        if state.hasCompletedReview && delta < 0 {
            state.hasCompletedReview = false
            state.currentIndex = max(0, state.items.count - 1)
            prewarmTriageNeighbors()
            return
        }
        let next = max(0, min(state.items.count - 1, state.currentIndex + delta))
        guard next != state.currentIndex else { return }
        state.hasCompletedReview = false
        state.currentIndex = next
        prewarmTriageNeighbors()
    }

    func triageKeepAndAdvance() {
        let state = triageState
        guard state.isPresented, !state.hasCompletedReview, let asset = state.currentAsset else { return }
        let idx = state.currentIndex
        let prevVerdict = state.verdict(for: asset.assetId)
        let prevFav = asset.isFavorite
        let prevRating = asset.rating

        state.undoStack.append(
            TriageUndoEntry(
                assetId: asset.assetId,
                index: idx,
                previousVerdict: prevVerdict,
                previousFavorite: prevFav,
                previousRating: prevRating,
                performedTrashRPC: false
            )
        )
        state.verdicts[asset.assetId] = .kept

        let shouldSetFavorite = !prevFav
        if shouldSetFavorite {
            updateTriageAssetSnapshot(assetId: asset.assetId, isFavorite: true)
            Task { [weak self] in
                guard let self else { return }
                if let idx = self.assetIndexById[asset.assetId], idx < self.assets.count {
                    if !self.assets[idx].isFavorite { await self.toggleFavorite(assetId: asset.assetId) }
                } else if self.dataSourceMode == .unixSocketRPC {
                    _ = await self.commitRPCEdit(assetId: asset.assetId, isFavorite: true)
                } else {
                    _ = await self.localBackend.toggleFavorite(assetId: asset.assetId)
                }
            }
        }
        advanceAfterTriageDecision(from: idx)
    }

    func triageSetRatingAndAdvance(_ rating: Int) {
        let state = triageState
        guard state.isPresented, !state.hasCompletedReview, let asset = state.currentAsset else { return }
        let clamped = max(0, min(5, rating))
        let idx = state.currentIndex
        let prevVerdict = state.verdict(for: asset.assetId)

        state.undoStack.append(
            TriageUndoEntry(
                assetId: asset.assetId,
                index: idx,
                previousVerdict: prevVerdict,
                previousFavorite: asset.isFavorite,
                previousRating: asset.rating,
                performedTrashRPC: false
            )
        )
        state.verdicts[asset.assetId] = clamped > 0 ? .kept : .undecided
        updateTriageAssetSnapshot(assetId: asset.assetId, rating: clamped)

        Task { [weak self] in
            guard let self else { return }
            await self.setRating(assetId: asset.assetId, rating: clamped)
        }
        if clamped > 0 {
            advanceAfterTriageDecision(from: idx)
        }
    }

    func triageRejectAndAdvance() {
        let state = triageState
        guard state.isPresented, !state.hasCompletedReview, let asset = state.currentAsset else { return }
        let idx = state.currentIndex
        let prevVerdict = state.verdict(for: asset.assetId)
        guard prevVerdict != .rejected else {
            advanceAfterTriageDecision(from: idx)
            return
        }

        let performRPC = (dataSourceMode == .unixSocketRPC)
        state.undoStack.append(
            TriageUndoEntry(
                assetId: asset.assetId,
                index: idx,
                previousVerdict: prevVerdict,
                previousFavorite: asset.isFavorite,
                previousRating: asset.rating,
                performedTrashRPC: performRPC
            )
        )
        state.verdicts[asset.assetId] = .rejected

        if performRPC {
            let assetId = asset.assetId
            state.isMutatingTrash = true
            Task { [weak self] in
                guard let self else { return }
                defer { self.triageState.isMutatingTrash = false }
                do {
                    _ = try await self.rpcBackend.assetsTrash(AssetsBatchIdsParams(assetIds: [assetId]))
                    self.triageState.didMutateRemoteLibrary = true
                } catch {
                    if self.triageState.verdicts[assetId] == .rejected {
                        self.triageState.verdicts[assetId] = prevVerdict
                    }
                    if let lastIdx = self.triageState.undoStack.lastIndex(where: { $0.assetId == assetId && $0.performedTrashRPC }) {
                        self.triageState.undoStack.remove(at: lastIdx)
                    }
                    self.showToast("移入废片失败：\(error.localizedDescription)", isError: true)
                }
            }
        }
        advanceAfterTriageDecision(from: idx)
    }

    func triageUndoLast() {
        let state = triageState
        guard state.isPresented, let entry = state.undoStack.popLast() else { return }
        state.hasCompletedReview = false
        state.currentIndex = max(0, min(state.items.count - 1, entry.index))
        state.verdicts[entry.assetId] = entry.previousVerdict

        let currentItem = state.items.first(where: { $0.assetId == entry.assetId })
        let needsFavoriteRestore = currentItem.map { $0.isFavorite != entry.previousFavorite } ?? false
        let needsRatingRestore = currentItem.map { $0.rating != entry.previousRating } ?? false

        if needsFavoriteRestore || needsRatingRestore {
            updateTriageAssetSnapshot(
                assetId: entry.assetId,
                isFavorite: entry.previousFavorite,
                rating: entry.previousRating
            )
        }

        Task { [weak self] in
            guard let self else { return }
            if entry.performedTrashRPC {
                do {
                    _ = try await self.rpcBackend.assetsRestore(AssetsBatchIdsParams(assetIds: [entry.assetId]))
                    self.triageState.didMutateRemoteLibrary = true
                } catch {
                    self.showToast("撤销废片标记失败：\(error.localizedDescription)", isError: true)
                }
            }
            if needsFavoriteRestore {
                if let idx = self.assetIndexById[entry.assetId], idx < self.assets.count {
                    if self.assets[idx].isFavorite != entry.previousFavorite {
                        await self.toggleFavorite(assetId: entry.assetId)
                    }
                } else if self.dataSourceMode == .unixSocketRPC {
                    _ = await self.commitRPCEdit(assetId: entry.assetId, isFavorite: entry.previousFavorite)
                }
            }
            if needsRatingRestore {
                await self.setRating(assetId: entry.assetId, rating: entry.previousRating)
            }
        }
        prewarmTriageNeighbors()
    }

    func triageReviewFromStart() {
        let state = triageState
        guard state.isPresented, !state.items.isEmpty else { return }
        state.hasCompletedReview = false
        state.currentIndex = 0
        prewarmTriageNeighbors()
    }

    private func advanceAfterTriageDecision(from index: Int) {
        let state = triageState
        guard !state.items.isEmpty else { return }
        if index + 1 < state.items.count {
            state.currentIndex = index + 1
            prewarmTriageNeighbors()
        } else if state.undecidedCount == 0 {
            state.hasCompletedReview = true
        } else if let nextUndecided = state.items.firstIndex(where: { state.verdict(for: $0.assetId) == .undecided }) {
            state.currentIndex = nextUndecided
            prewarmTriageNeighbors()
        }
    }

    private func updateTriageAssetSnapshot(assetId: String, isFavorite: Bool? = nil, rating: Int? = nil) {
        let state = triageState
        guard let idx = state.items.firstIndex(where: { $0.assetId == assetId }) else { return }
        if let isFavorite { state.items[idx].isFavorite = isFavorite }
        if let rating { state.items[idx].rating = rating }
    }

    private func prewarmTriageNeighbors() {
        let state = triageState
        let indices = [
            state.currentIndex + 1,
            state.currentIndex + 2,
            state.currentIndex - 1
        ].filter { $0 >= 0 && $0 < state.items.count }

        var batch: [(String, MediaKind)] = []
        batch.reserveCapacity(indices.count)
        for idx in indices {
            let item = state.items[idx]
            guard item.isOnline, let path = fastPreviewPath(for: item.assetId) else { continue }
            batch.append((path, item.mediaKind))
        }
        guard !batch.isEmpty else { return }
        ThumbnailCache.shared.prefetch(items: batch, maxPixelSize: preferences.lightboxQuality.maxPixelSize)
    }
}
