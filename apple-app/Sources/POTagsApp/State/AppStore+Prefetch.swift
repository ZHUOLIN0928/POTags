import Foundation
import POTagsCore

/// Directional lookahead prefetch extension with frame-level coalescing so rapid
/// `.onAppear` bursts cover 3-4 screens ahead without cancelling useful work.
@MainActor
public extension AppStore {
    func prefetchDirectionallyAround(assetId: String, isScrollingDown: Bool = true) {
        guard let idx = assetIndexById[assetId], !gridItems.isEmpty else { return }
        PrefetchCoalescer.enqueue(store: self, index: idx, isScrollingDown: isScrollingDown)
    }

    fileprivate func flushDirectionalPrefetch(minIdx: Int, maxIdx: Int, isScrollingDown: Bool) {
        guard !gridItems.isEmpty else { return }
        let clampedMin = max(0, min(minIdx, gridItems.count - 1))
        let clampedMax = max(clampedMin, min(maxIdx, gridItems.count - 1))

        let start = max(0, clampedMin - (isScrollingDown ? 24 : 96))
        let end = min(gridItems.count, clampedMax + (isScrollingDown ? 96 : 24) + 1)
        guard start < end else { return }

        let newRange = start..<end
        if lastPrefetchRange.lowerBound <= newRange.lowerBound && lastPrefetchRange.upperBound >= newRange.upperBound {
            return
        }
        let oldRange = lastPrefetchRange
        lastPrefetchRange = newRange

        let bucketSize = thumbnailBucketPixelSize
        // Enqueue from the leading edge outward so closest upcoming rows enter the queue first.
        var orderedIndices: [Int] = []
        orderedIndices.reserveCapacity(newRange.count)
        if isScrollingDown {
            let forwardStart = min(end, clampedMax + 1)
            for i in forwardStart..<end where !oldRange.contains(i) { orderedIndices.append(i) }
            for i in stride(from: min(clampedMax, end - 1), through: start, by: -1) where !oldRange.contains(i) {
                orderedIndices.append(i)
            }
        } else {
            let backwardEnd = max(start, clampedMin)
            for i in stride(from: backwardEnd - 1, through: start, by: -1) where !oldRange.contains(i) {
                orderedIndices.append(i)
            }
            for i in clampedMin..<end where !oldRange.contains(i) { orderedIndices.append(i) }
        }

        var batch: [(String, MediaKind)] = []
        batch.reserveCapacity(min(128, orderedIndices.count))
        for i in orderedIndices {
            let item = gridItems[i]
            if let path = item.thumbnailPath ?? item.filePath ?? fastPreviewPath(for: item.assetId) {
                batch.append((path, item.mediaKind))
            }
            if batch.count >= 128 { break }
        }
        guard !batch.isEmpty else { return }
        ThumbnailCache.shared.prefetch(items: batch, maxPixelSize: bucketSize)
    }
}

@MainActor
private enum PrefetchCoalescer {
    @MainActor
    private final class PendingState {
        weak var store: AppStore?
        var minIdx: Int
        var maxIdx: Int
        var isScrollingDown: Bool
        var nonce: Int
        var selection: SidebarDestination?
        var flushTask: Task<Void, Never>?

        init(store: AppStore, index: Int, isScrollingDown: Bool) {
            self.store = store
            self.minIdx = index
            self.maxIdx = index
            self.isScrollingDown = isScrollingDown
            self.nonce = store.gridRefreshNonce
            self.selection = store.selection
        }
    }

    private static var pendingByStore: [ObjectIdentifier: PendingState] = [:]

    static func enqueue(store: AppStore, index: Int, isScrollingDown: Bool) {
        let key = ObjectIdentifier(store)
        pendingByStore = pendingByStore.filter { $0.value.store != nil }

        if let existing = pendingByStore[key],
           existing.nonce == store.gridRefreshNonce,
           existing.selection == store.selection {
            existing.minIdx = min(existing.minIdx, index)
            existing.maxIdx = max(existing.maxIdx, index)
            existing.isScrollingDown = isScrollingDown
            return
        }

        pendingByStore[key]?.flushTask?.cancel()
        let state = PendingState(store: store, index: index, isScrollingDown: isScrollingDown)
        pendingByStore[key] = state
        state.flushTask = Task { @MainActor [weak store] in
            await Task.yield()
            guard let store, let current = pendingByStore[key],
                  current.nonce == store.gridRefreshNonce,
                  current.selection == store.selection else {
                pendingByStore.removeValue(forKey: key)
                return
            }
            let minIdx = current.minIdx
            let maxIdx = current.maxIdx
            let down = current.isScrollingDown
            pendingByStore.removeValue(forKey: key)
            store.flushDirectionalPrefetch(minIdx: minIdx, maxIdx: maxIdx, isScrollingDown: down)
        }
    }
}
