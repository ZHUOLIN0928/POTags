import Foundation
import SwiftUI
import POTagsCore

public struct StoryboardStory: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let dateLabel: String
    public let locationLabel: String?
    public let peopleNames: [String]
    public let ocrExcerpt: String?
    public let coverAssetId: String
    public let collageAssetIds: [String]
    public let assetIds: [String]
    public let photoCount: Int
    public let videoCount: Int
    public let favoriteCount: Int
    public let highRatedCount: Int
    public let score: Double
    public let isFeatured: Bool

    public var totalCount: Int { assetIds.count }
}

/// 隔离的故事板策展状态（按时间段与地点聚类，纯前端即时生成，不改写后端）
@MainActor
@Observable
public final class StoryboardState {
    public var isPresented: Bool = false
    public var stories: [StoryboardStory] = []
    public var selectedStoryId: String?
    public var lastSignature: Int = 0

    public init() {}

    public var selectedStory: StoryboardStory? {
        guard let id = selectedStoryId else { return nil }
        return stories.first(where: { $0.id == id })
    }

    public var featuredStory: StoryboardStory? {
        stories.first(where: \.isFeatured) ?? stories.first
    }

    public var secondaryStories: [StoryboardStory] {
        guard let featuredId = featuredStory?.id else { return stories }
        return stories.filter { $0.id != featuredId }
    }
}

@MainActor
private enum StoryboardStateRegistry {
    private final class WeakBox {
        weak var store: AppStore?
        let state: StoryboardState

        init(store: AppStore, state: StoryboardState) {
            self.store = store
            self.state = state
        }
    }

    private static var entries: [ObjectIdentifier: WeakBox] = [:]

    static func state(for store: AppStore) -> StoryboardState {
        let key = ObjectIdentifier(store)
        if let existing = entries[key], existing.store === store {
            return existing.state
        }
        entries = entries.filter { $0.value.store != nil }
        let created = StoryboardState()
        entries[key] = WeakBox(store: store, state: created)
        return created
    }
}

@MainActor
private enum StoryboardClusterBuilder {
    private struct DatedAsset {
        let asset: AssetSummary
        let date: Date
        let shortPlace: String?
        let qualityScore: Double
    }

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日"
        return f
    }()

    private static let monthDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日"
        return f
    }()

    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月"
        return f
    }()

    static func signature(for assets: [AssetSummary], peopleCount: Int) -> Int {
        var hasher = Hasher()
        hasher.combine(assets.count)
        hasher.combine(peopleCount)
        if let first = assets.first {
            hasher.combine(first.assetId)
            hasher.combine(first.isFavorite)
            hasher.combine(first.rating)
        }
        if let last = assets.last {
            hasher.combine(last.assetId)
        }
        hasher.combine(assets.reduce(0) { $0 + ($1.isFavorite ? 1 : 0) })
        hasher.combine(assets.reduce(0) { $0 + $1.rating })
        return hasher.finalize()
    }

    static func build(
        from source: [AssetSummary],
        peopleForAsset: (String) -> [PersonCluster]
    ) -> [StoryboardStory] {
        let onlineAssets = source.filter(\.isOnline)
        guard !onlineAssets.isEmpty else { return [] }

        let dated: [DatedAsset] = onlineAssets.compactMap { asset in
            let date = parseDate(asset.capturedAt) ?? parseDate(asset.importedAt)
            guard let date else { return nil }
            let place = asset.locationLabel
                .map { LocationGeoService.shortPlaceName(from: $0) }
                .flatMap { $0.isEmpty || $0.contains("°") ? nil : $0 }
            return DatedAsset(
                asset: asset,
                date: date,
                shortPlace: place,
                qualityScore: scoreForCover(asset)
            )
        }
        .sorted { $0.date > $1.date }

        guard !dated.isEmpty else { return [] }

        // 按时间间隔（>18h）或地点变化（>4h）切分事件章节
        var rawGroups: [[DatedAsset]] = []
        var currentGroup: [DatedAsset] = []
        for item in dated {
            if let prev = currentGroup.last {
                let gapHours = abs(prev.date.timeIntervalSince(item.date)) / 3600.0
                let placeChanged: Bool = {
                    guard let a = prev.shortPlace, let b = item.shortPlace else { return false }
                    return a != b
                }()
                if gapHours > 18.0 || (placeChanged && gapHours > 4.0) {
                    rawGroups.append(currentGroup)
                    currentGroup = [item]
                } else {
                    currentGroup.append(item)
                }
            } else {
                currentGroup = [item]
            }
        }
        if !currentGroup.isEmpty {
            rawGroups.append(currentGroup)
        }

        let multiGroups = rawGroups.filter { $0.count >= 2 }
        let selectedGroups: [[DatedAsset]]
        if multiGroups.count >= 3 {
            selectedGroups = multiGroups
        } else if !multiGroups.isEmpty {
            let singleHighlights = rawGroups.filter { group in
                guard group.count == 1, let item = group.first else { return false }
                return item.asset.isFavorite || item.asset.rating >= 3 || item.shortPlace != nil || item.asset.hasOCRText
            }
            selectedGroups = (multiGroups + singleHighlights).sorted { lhs, rhs in
                (lhs.first?.date ?? .distantPast) > (rhs.first?.date ?? .distantPast)
            }
        } else {
            selectedGroups = rawGroups
        }

        let drafts: [StoryboardStory] = selectedGroups.prefix(36).map { group in
            makeStory(from: group, peopleForAsset: peopleForAsset)
        }
        guard !drafts.isEmpty else { return [] }

        let featuredIndex = drafts.indices.max(by: { lhs, rhs in
            if abs(drafts[lhs].score - drafts[rhs].score) > 0.01 {
                return drafts[lhs].score < drafts[rhs].score
            }
            return drafts[lhs].totalCount < drafts[rhs].totalCount
        }) ?? 0

        return drafts.enumerated().map { idx, story in
            StoryboardStory(
                id: story.id,
                title: story.title,
                dateLabel: story.dateLabel,
                locationLabel: story.locationLabel,
                peopleNames: story.peopleNames,
                ocrExcerpt: story.ocrExcerpt,
                coverAssetId: story.coverAssetId,
                collageAssetIds: story.collageAssetIds,
                assetIds: story.assetIds,
                photoCount: story.photoCount,
                videoCount: story.videoCount,
                favoriteCount: story.favoriteCount,
                highRatedCount: story.highRatedCount,
                score: story.score,
                isFeatured: idx == featuredIndex
            )
        }
    }

    private static func makeStory(
        from group: [DatedAsset],
        peopleForAsset: (String) -> [PersonCluster]
    ) -> StoryboardStory {
        let ranked = group.sorted { lhs, rhs in
            if abs(lhs.qualityScore - rhs.qualityScore) > 0.01 {
                return lhs.qualityScore > rhs.qualityScore
            }
            return lhs.date > rhs.date
        }
        let cover = ranked[0].asset
        let collage = ranked.dropFirst().prefix(4).map(\.asset.assetId)

        var placeCounts: [String: Int] = [:]
        var personCounts: [String: Int] = [:]
        var photoCount = 0
        var videoCount = 0
        var favoriteCount = 0
        var highRatedCount = 0
        var ocrExcerpt: String?

        for item in group {
            if let p = item.shortPlace {
                placeCounts[p, default: 0] += 1
            }
            for person in peopleForAsset(item.asset.assetId) {
                personCounts[person.name, default: 0] += 1
            }
            if item.asset.mediaKind == .video {
                videoCount += 1
            } else {
                photoCount += 1
            }
            if item.asset.isFavorite { favoriteCount += 1 }
            if item.asset.rating >= 4 { highRatedCount += 1 }
            if ocrExcerpt == nil, let rawOCR = item.asset.ocrTextSummary {
                let firstLine = rawOCR
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first(where: { $0.count >= 4 })
                if let firstLine, firstLine != "未识别到文字" {
                    ocrExcerpt = firstLine.count > 34 ? String(firstLine.prefix(34)) + "…" : firstLine
                }
            }
        }

        let dominantPlace = placeCounts.max(by: { lhs, rhs in
            lhs.value == rhs.value ? lhs.key > rhs.key : lhs.value < rhs.value
        })?.key

        let topPeople = personCounts
            .sorted { lhs, rhs in
                lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
            }
            .prefix(3)
            .map(\.key)

        let newest = group.first?.date ?? Date()
        let oldest = group.last?.date ?? newest
        let dateLabel = formatDateRange(start: oldest, end: newest)

        let title: String
        if let dominantPlace {
            title = dominantPlace
        } else if let firstPerson = topPeople.first {
            title = "与\(firstPerson)的片段"
        } else {
            title = dayFormatter.string(from: newest)
        }

        let storyScore = min(40.0, Double(group.count) * 2.2)
            + Double(favoriteCount) * 14.0
            + Double(highRatedCount) * 10.0
            + (dominantPlace != nil ? 12.0 : 0.0)
            + (!topPeople.isEmpty ? 8.0 : 0.0)
            + (ocrExcerpt != nil ? 4.0 : 0.0)
            + (ranked.first?.qualityScore ?? 0) * 0.15

        let id = "story-\(cover.assetId)-\(Int(oldest.timeIntervalSince1970))"
        return StoryboardStory(
            id: id,
            title: title,
            dateLabel: dateLabel,
            locationLabel: dominantPlace,
            peopleNames: topPeople,
            ocrExcerpt: ocrExcerpt,
            coverAssetId: cover.assetId,
            collageAssetIds: Array(collage),
            assetIds: group.map(\.asset.assetId),
            photoCount: photoCount,
            videoCount: videoCount,
            favoriteCount: favoriteCount,
            highRatedCount: highRatedCount,
            score: storyScore,
            isFeatured: false
        )
    }

    private static func scoreForCover(_ asset: AssetSummary) -> Double {
        var score: Double = 0
        if asset.isFavorite { score += 100 }
        score += Double(asset.rating) * 18
        if asset.mediaKind != .video { score += 14 }
        if let w = asset.width, let h = asset.height, w > h { score += 12 }
        if let signals = asset.signals {
            for sig in signals {
                if sig.signalType == "quality_score", let obj = sig.payloadJson?.objectValue {
                    if case .number(let overall) = obj["overall_score"] {
                        score += overall * 30
                    }
                    if obj["is_blurry"]?.boolValue == true {
                        score -= 22
                    }
                } else if sig.signalType == "aesthetic_score", let obj = sig.payloadJson?.objectValue,
                          case .number(let aesthetic) = obj["aesthetic_score"] {
                    score += aesthetic * 24
                }
            }
        }
        return score
    }

    private static func formatDateRange(start: Date, end: Date) -> String {
        let cal = Calendar.current
        if cal.isDate(start, inSameDayAs: end) {
            return dayFormatter.string(from: end)
        }
        if cal.component(.year, from: start) == cal.component(.year, from: end) {
            if cal.component(.month, from: start) == cal.component(.month, from: end) {
                return "\(monthFormatter.string(from: end)) · \(cal.component(.day, from: start))–\(cal.component(.day, from: end))日"
            }
            return "\(cal.component(.year, from: end))年 \(monthDayFormatter.string(from: start))–\(monthDayFormatter.string(from: end))"
        }
        return "\(dayFormatter.string(from: start)) – \(dayFormatter.string(from: end))"
    }

    private static func parseDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return isoFractional.date(from: raw) ?? isoStandard.date(from: raw)
    }
}

@MainActor
public extension AppStore {
    var storyboardState: StoryboardState {
        StoryboardStateRegistry.state(for: self)
    }

    func openStoryboard() {
        lightboxAssetId = nil
        isImmersivePreview = false
        showInspector = false
        selectionState.clear()
        rebuildStoryboard(force: false)
        withAnimation(POTagsTheme.springQuickFade) {
            storyboardState.isPresented = true
        }
    }

    func closeStoryboard() {
        guard storyboardState.isPresented else { return }
        storyboardState.selectedStoryId = nil
        withAnimation(POTagsTheme.springQuickFade) {
            storyboardState.isPresented = false
        }
    }

    func rebuildStoryboard(force: Bool = false) {
        let source = cachedAllAssets.isEmpty ? assets : cachedAllAssets
        let sig = StoryboardClusterBuilder.signature(for: source, peopleCount: people.count)
        let state = storyboardState
        guard force || state.lastSignature != sig || state.stories.isEmpty else { return }
        state.lastSignature = sig
        state.stories = StoryboardClusterBuilder.build(
            from: source,
            peopleForAsset: { [weak self] assetId in
                self?.peopleForAsset(assetId) ?? []
            }
        )
        if let selectedId = state.selectedStoryId, !state.stories.contains(where: { $0.id == selectedId }) {
            state.selectedStoryId = nil
        }
    }

    func storyboardAssets(for story: StoryboardStory) -> [AssetSummary] {
        let lookup = cachedAllAssets.isEmpty ? assets : cachedAllAssets
        var byId: [String: AssetSummary] = [:]
        byId.reserveCapacity(lookup.count)
        for item in lookup {
            byId[item.assetId] = item
        }
        return story.assetIds.compactMap { byId[$0] }
    }

    func storyboardAssetSummary(id: String) -> AssetSummary? {
        if let idx = cachedAllAssetIndexById[id], idx < cachedAllAssets.count {
            return cachedAllAssets[idx]
        }
        if let idx = assetIndexById[id], idx < assets.count {
            return assets[idx]
        }
        return nil
    }

    func openStoryAssetInLightbox(assetId: String) {
        if assetIndexById[assetId] != nil {
            openLightbox(assetId: assetId)
            return
        }
        closeStoryboard()
        selectDestination(.allPhotos)
        if assetIndexById[assetId] != nil {
            openLightbox(assetId: assetId)
        } else {
            pendingLightboxAssetId = assetId
        }
    }

    func triageStory(_ story: StoryboardStory) {
        let list = storyboardAssets(for: story)
        openTriage(assets: list, title: story.title)
    }
}
