import Foundation
import CoreGraphics
import Observation

/// Isolated scroll-driven sticky month header state.
/// Only `HeaderDynamicTitleView` observes `activeMonthTitle`, so scrolling
/// across month boundaries never invalidates the photo grid.
@MainActor
@Observable
public final class GridStickyHeaderState {
    public var activeMonthTitle: String?

    @ObservationIgnored
    private var bucketOrder: [String] = []
    @ObservationIgnored
    private var bucketTitles: [String: String] = [:]
    @ObservationIgnored
    private var bucketMinYs: [String: CGFloat] = [:]

    public init() {}

    public func syncBuckets(_ buckets: [(id: String, title: String)]) {
        let newOrder = buckets.map(\.id)
        guard newOrder != bucketOrder else { return }
        bucketOrder = newOrder
        bucketTitles = Dictionary(uniqueKeysWithValues: buckets.map { ($0.id, $0.title) })
        let validIds = Set(newOrder)
        bucketMinYs = bucketMinYs.filter { validIds.contains($0.key) }
        recomputeActiveTitle()
    }

    public func updateHeaderMinY(_ minY: CGFloat, for bucketId: String, threshold: CGFloat = 54) {
        if let prev = bucketMinYs[bucketId], abs(prev - minY) < 0.5 { return }
        bucketMinYs[bucketId] = minY
        recomputeActiveTitle(threshold: threshold)
    }

    public func reset() {
        bucketMinYs.removeAll()
        if activeMonthTitle != nil {
            activeMonthTitle = nil
        }
    }

    private func recomputeActiveTitle(threshold: CGFloat = 54) {
        var candidate: String?
        for id in bucketOrder {
            guard let minY = bucketMinYs[id] else { continue }
            if minY <= threshold {
                candidate = bucketTitles[id]
            }
        }
        if activeMonthTitle != candidate {
            activeMonthTitle = candidate
        }
    }
}
