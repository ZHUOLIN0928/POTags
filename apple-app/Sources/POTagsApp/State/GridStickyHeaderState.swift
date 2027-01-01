import Foundation
import CoreGraphics
import Observation
import POTagsCore

/// Isolated scroll-driven sticky month header state with continuous push-up transition
/// and scroll-direction hysteresis (State A: top primary, State B: date promoted, State C: primary + date pill).
/// Only `HeaderDynamicTitleView` and `HeaderActiveDatePillView` observe these properties.
@MainActor
@Observable
public final class GridStickyHeaderState {
    public var activeMonthTitle: String?
    public var incomingMonthTitle: String?
    public var pushProgress: CGFloat = 0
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

    public static let defaultThreshold: CGFloat = 56
    public static let pushBand: CGFloat = 24
    private static let directionHysteresis: CGFloat = 20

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

    public func updateFlatGridMonthTitle(_ title: String?, flatTopThreshold: CGFloat = 44) {
        isMonthGroupedMode = false
        flatGridMonthTitle = title
        let scrolledPast = lastScrollOffsetY > flatTopThreshold && title != nil
        let nextActive = scrolledPast ? title : nil
        if activeMonthTitle != nextActive { activeMonthTitle = nextActive }
        if incomingMonthTitle != nil { incomingMonthTitle = nil }
        if pushProgress != 0 { pushProgress = 0 }
        if isScrolledPastTop != scrolledPast { isScrolledPastTop = scrolledPast }
        if !scrolledPast && isRevealingPrimaryTitle { isRevealingPrimaryTitle = false }
    }

    public func updateViewportScroll(
        contentMinY: CGFloat,
        isFlatGrid: Bool,
        anchorTracker: GridScrollAnchorTracker,
        assets: [AssetSummary],
        indexById: [String: Int],
        flatTopThreshold: CGFloat = 44
    ) {
        if isFlatGrid {
            let topTitle = anchorTracker.topAnchorId(preferred: nil, indexById: indexById).flatMap { id -> String? in
                guard let idx = indexById[id], idx < assets.count else { return nil }
                return Self.monthTitle(for: assets[idx])
            }
            updateFlatGridMonthTitle(topTitle, flatTopThreshold: flatTopThreshold)
        }
        updateScrollOffset(contentMinY, flatTopThreshold: flatTopThreshold)
    }

    public func updateScrollOffset(_ contentMinY: CGFloat, flatTopThreshold: CGFloat = 44) {
        let offsetY = max(0, -contentMinY)
        let scrolledPast = isMonthGroupedMode
            ? (activeMonthTitle != nil)
            : (offsetY > flatTopThreshold && flatGridMonthTitle != nil)

        if abs(offsetY - lastScrollOffsetY) < 0.5 {
            if isScrolledPastTop != scrolledPast { isScrolledPastTop = scrolledPast }
            if !scrolledPast && isRevealingPrimaryTitle { isRevealingPrimaryTitle = false }
            return
        }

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

        if !isMonthGroupedMode {
            let nextActive = scrolledPast ? flatGridMonthTitle : nil
            if activeMonthTitle != nextActive { activeMonthTitle = nextActive }
        }
        if !scrolledPast {
            if isRevealingPrimaryTitle { isRevealingPrimaryTitle = false }
            directionAnchorY = offsetY
        }
        if isScrolledPastTop != scrolledPast { isScrolledPastTop = scrolledPast }
    }

    public func reset() {
        bucketMinYs.removeAll()
        flatGridMonthTitle = nil
        lastScrollOffsetY = 0
        directionAnchorY = 0
        currentScrollDirectionIsDown = true
        if activeMonthTitle != nil { activeMonthTitle = nil }
        if incomingMonthTitle != nil { incomingMonthTitle = nil }
        if pushProgress != 0 { pushProgress = 0 }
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
        let band = Self.pushBand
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
            if let nextMinY = bucketMinYs[nextId], nextMinY > threshold && nextMinY < threshold + band {
                nextIncomingTitle = bucketTitles[nextId]
                nextProgress = min(1, max(0, (threshold + band - nextMinY) / band))
            }
        }

        if activeMonthTitle != nextActiveTitle { activeMonthTitle = nextActiveTitle }
        if incomingMonthTitle != nextIncomingTitle { incomingMonthTitle = nextIncomingTitle }
        if abs(pushProgress - nextProgress) > 0.01 { pushProgress = nextProgress }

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
