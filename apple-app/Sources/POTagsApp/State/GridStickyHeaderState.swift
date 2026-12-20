import Foundation
import CoreGraphics
import Observation

/// Isolated scroll-driven sticky month header state with continuous push-up transition.
/// Only `HeaderDynamicTitleView` observes these properties so scrolling never invalidates the photo grid.
@MainActor
@Observable
public final class GridStickyHeaderState {
    public var activeMonthTitle: String?
    public var incomingMonthTitle: String?
    public var pushProgress: CGFloat = 0

    @ObservationIgnored
    private var bucketOrder: [String] = []
    @ObservationIgnored
    private var bucketTitles: [String: String] = [:]
    @ObservationIgnored
    private var bucketMinYs: [String: CGFloat] = [:]

    public init() {}

    public func syncBuckets(_ buckets: [(id: String, title: String)]) {
        var newOrder: [String] = []
        newOrder.reserveCapacity(buckets.count)
        var newTitles: [String: String] = Dictionary(minimumCapacity: buckets.count)
        for bucket in buckets where newTitles[bucket.id] == nil {
            newOrder.append(bucket.id)
            newTitles[bucket.id] = bucket.title
        }
        guard newOrder != bucketOrder || newTitles != bucketTitles else { return }
        bucketOrder = newOrder
        bucketTitles = newTitles
        let validIds = Set(newOrder)
        bucketMinYs = bucketMinYs.filter { validIds.contains($0.key) }
        recomputeActiveTitle()
    }

    public static let defaultThreshold: CGFloat = 56

    public func updateHeaderMinY(_ minY: CGFloat, for bucketId: String, threshold: CGFloat = GridStickyHeaderState.defaultThreshold) {
        if let prev = bucketMinYs[bucketId], abs(prev - minY) < 0.5 { return }
        bucketMinYs[bucketId] = minY
        recomputeActiveTitle(threshold: threshold)
    }

    public func removeHeaderMinY(for bucketId: String, threshold: CGFloat = GridStickyHeaderState.defaultThreshold) {
        guard let lastMinY = bucketMinYs[bucketId] else { return }
        // Retain scrolled-above buckets so fast scrolling or long months never drop the sticky title.
        if lastMinY <= threshold {
            return
        }
        bucketMinYs.removeValue(forKey: bucketId)
        recomputeActiveTitle(threshold: threshold)
    }

    public func reset() {
        bucketMinYs.removeAll()
        if activeMonthTitle != nil { activeMonthTitle = nil }
        if incomingMonthTitle != nil { incomingMonthTitle = nil }
        if pushProgress != 0 { pushProgress = 0 }
    }

    private func recomputeActiveTitle(threshold: CGFloat = GridStickyHeaderState.defaultThreshold) {
        let pushBand: CGFloat = 28
        var activeIdx: Int?
        for (idx, id) in bucketOrder.enumerated() {
            guard let minY = bucketMinYs[id] else { continue }
            if minY <= threshold {
                activeIdx = idx
            }
        }
        let nextActiveTitle = activeIdx.flatMap { bucketTitles[bucketOrder[$0]] }
        var nextIncomingTitle: String?
        var nextProgress: CGFloat = 0

        let lookaheadIdx = (activeIdx ?? -1) + 1
        if lookaheadIdx < bucketOrder.count {
            let nextId = bucketOrder[lookaheadIdx]
            if let nextMinY = bucketMinYs[nextId], nextMinY > threshold && nextMinY < threshold + pushBand {
                nextIncomingTitle = bucketTitles[nextId]
                nextProgress = min(1, max(0, (threshold + pushBand - nextMinY) / pushBand))
            }
        }

        if activeMonthTitle != nextActiveTitle { activeMonthTitle = nextActiveTitle }
        if incomingMonthTitle != nextIncomingTitle { incomingMonthTitle = nextIncomingTitle }
        if abs(pushProgress - nextProgress) > 0.01 { pushProgress = nextProgress }
    }
}

/// Non-observable visible cell anchor tracker so grid zoom preserves scroll position with zero scroll-time SwiftUI redraws.
@MainActor
public final class GridScrollAnchorTracker {
    private var visibleIds: Set<String> = []

    public init() {}

    public func markAppeared(_ id: String) {
        visibleIds.insert(id)
    }

    public func markDisappeared(_ id: String) {
        visibleIds.remove(id)
    }

    public func reset() {
        visibleIds.removeAll()
    }

    public func topAnchorId(preferred: String?, indexById: [String: Int]) -> String? {
        if let preferred, visibleIds.contains(preferred) {
            return preferred
        }
        var bestId: String?
        var bestIdx = Int.max
        for id in visibleIds {
            if let idx = indexById[id], idx < bestIdx {
                bestIdx = idx
                bestId = id
            }
        }
        return bestId
    }
}
