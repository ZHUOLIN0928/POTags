import Foundation
import CoreGraphics
import Observation
import POTagsCore

/// Isolated scroll-driven sticky header state driven by native 120Hz `ScrollView.onScrollGeometryChange`.
/// - State A (at top): Primary title (library / album / person / category) + count subtitle.
/// - State B (scrolled down, scrolling down): Active date/location promoted to primary headline.
/// - State C (scrolled down, scrolling up): Primary title smoothly emerges on top while active date
///   glides downward and scales into a secondary badge directly underneath.
@MainActor
@Observable
public final class GridStickyHeaderState {
    public var activeMonthTitle: String?
    public var isScrolledPastTop: Bool = false
    public var isRevealingPrimaryTitle: Bool = false

    @ObservationIgnored
    public private(set) var currentScrollDirectionIsDown: Bool = true
    @ObservationIgnored
    private var bucketOrder: [String] = []
    @ObservationIgnored
    private var bucketTitles: [String: String] = [:]
    @ObservationIgnored
    private var bucketMinYs: [String: CGFloat] = [:]
    @ObservationIgnored
    private var lastScrollOffsetY: CGFloat = 0
    @ObservationIgnored
    private var directionAnchorY: CGFloat = 0
    @ObservationIgnored
    private var flatGridMonthTitle: String?
    @ObservationIgnored
    private var isMonthGroupedMode: Bool = true

    /// Y coordinate in `photoGridViewport` below which a month header hands off to the floating bar.
    /// PhotoGridHeaderBar occupies y = 0..72; resting bucket 0 starts at y = 92.
    public static let defaultThreshold: CGFloat = 64
    public static let fadeBand: CGFloat = 20
    private static let directionHysteresis: CGFloat = 12

    public init() {}

    public func syncBuckets(_ buckets: [(id: String, title: String)]) {
        isMonthGroupedMode = true
        flatGridMonthTitle = nil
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

    public func updateHeaderMinY(
        _ minY: CGFloat,
        for bucketId: String,
        threshold: CGFloat = GridStickyHeaderState.defaultThreshold
    ) {
        if let prev = bucketMinYs[bucketId], abs(prev - minY) < 0.5 { return }
        bucketMinYs[bucketId] = minY
        recomputeActiveTitle(threshold: threshold)
    }

    public func removeHeaderMinY(
        for bucketId: String,
        threshold: CGFloat = GridStickyHeaderState.defaultThreshold
    ) {
        guard let lastMinY = bucketMinYs[bucketId] else { return }
        // Retain scrolled-above buckets so fast scrolling or long months never drop the sticky title.
        if lastMinY <= threshold {
            return
        }
        bucketMinYs.removeValue(forKey: bucketId)
        recomputeActiveTitle(threshold: threshold)
    }

    public func updateScrollGeometry(
        scrollOffsetY: CGFloat,
        isFlatGrid: Bool,
        anchorTracker: GridScrollAnchorTracker,
        assets: [AssetSummary],
        indexById: [String: Int],
        topThreshold: CGFloat = 32
    ) {
        let offsetY = max(0, scrollOffsetY)
        isMonthGroupedMode = !isFlatGrid

        if isFlatGrid {
            flatGridMonthTitle = anchorTracker.topAnchorId(preferred: nil, indexById: indexById).flatMap { id -> String? in
                guard let idx = indexById[id], idx < assets.count else { return nil }
                return Self.monthTitle(for: assets[idx])
            }
        }

        // Resolve active month cleanly at both extremes (resting top vs mid-list jump).
        if offsetY <= 18 {
            if activeMonthTitle != nil { activeMonthTitle = nil }
        } else if isFlatGrid {
            let nextTitle = offsetY > topThreshold ? flatGridMonthTitle : nil
            if activeMonthTitle != nextTitle { activeMonthTitle = nextTitle }
        } else if offsetY > topThreshold && activeMonthTitle == nil {
            // Fallback if scrollbar jumped past bucket 0 before LazyVStack reported minY.
            if let fallback = bucketOrder.first.flatMap({ bucketTitles[$0] }) {
                activeMonthTitle = fallback
            }
        }

        let scrolledPast = offsetY > topThreshold && activeMonthTitle != nil

        if abs(offsetY - lastScrollOffsetY) >= 0.5 {
            if offsetY > lastScrollOffsetY {
                currentScrollDirectionIsDown = true
                if isRevealingPrimaryTitle {
                    if offsetY - directionAnchorY >= Self.directionHysteresis {
                        isRevealingPrimaryTitle = false
                        directionAnchorY = offsetY
                    }
                } else {
                    directionAnchorY = max(directionAnchorY, offsetY)
                }
            } else if offsetY < lastScrollOffsetY {
                currentScrollDirectionIsDown = false
                if !isRevealingPrimaryTitle {
                    if scrolledPast && directionAnchorY - offsetY >= Self.directionHysteresis {
                        isRevealingPrimaryTitle = true
                        directionAnchorY = offsetY
                    }
                } else {
                    directionAnchorY = min(directionAnchorY, offsetY)
                }
            }
            lastScrollOffsetY = offsetY
        }

        if !scrolledPast {
            if isRevealingPrimaryTitle { isRevealingPrimaryTitle = false }
            directionAnchorY = offsetY
        }
        if isScrolledPastTop != scrolledPast {
            isScrolledPastTop = scrolledPast
        }
    }

    public func reset() {
        bucketMinYs.removeAll()
        flatGridMonthTitle = nil
        lastScrollOffsetY = 0
        directionAnchorY = 0
        currentScrollDirectionIsDown = true
        if activeMonthTitle != nil { activeMonthTitle = nil }
        if isScrolledPastTop { isScrolledPastTop = false }
        if isRevealingPrimaryTitle { isRevealingPrimaryTitle = false }
    }

    public static func monthTitle(for asset: AssetSummary) -> String? {
        guard let capturedAt = asset.capturedAt else { return nil }
        let key = CatalogTime.monthKey(capturedAt, calendar: Calendar.current)
        guard key.count == 7,
              let monthInt = Int(key.suffix(2)),
              (1...12).contains(monthInt)
        else { return nil }
        return "\(key.prefix(4))年\(monthInt)月"
    }

    private func recomputeActiveTitle(threshold: CGFloat = GridStickyHeaderState.defaultThreshold) {
        guard isMonthGroupedMode else { return }
        if lastScrollOffsetY <= 18 {
            if activeMonthTitle != nil { activeMonthTitle = nil }
            if isRevealingPrimaryTitle { isRevealingPrimaryTitle = false }
            if isScrolledPastTop { isScrolledPastTop = false }
            return
        }
        var activeIdx: Int?
        for (idx, id) in bucketOrder.enumerated() {
            guard let minY = bucketMinYs[id] else { continue }
            if minY <= threshold {
                activeIdx = idx
            }
        }
        let nextActiveTitle = activeIdx.flatMap { bucketTitles[bucketOrder[$0]] }
        if activeMonthTitle != nextActiveTitle {
            activeMonthTitle = nextActiveTitle
        }
        let scrolledPast = nextActiveTitle != nil
        if !scrolledPast && isRevealingPrimaryTitle {
            isRevealingPrimaryTitle = false
        }
        if isScrolledPastTop != scrolledPast {
            isScrolledPastTop = scrolledPast
        }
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
