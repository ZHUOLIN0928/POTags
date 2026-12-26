import Foundation
import SwiftUI
import AppKit
import POTagsCore

public enum CommandPaletteSection: String, Identifiable, Sendable {
    case navigation = "导航"
    case actions = "操作"
    case assets = "匹配照片"
    case search = "语义搜索"

    public var id: String { rawValue }
}

public enum CommandPaletteCommandID: String, Equatable, Sendable {
    case navAllPhotos, navFavorites, navStoryboard, navTriage
    case navPlaces, navPeople, navVault, navBackgroundTasks, navRecent
    case openSettings, refreshLibrary, reclusterStoryboard
    case toggleBackgroundAnalysis, toggleInspector
}

public enum CommandPaletteItemKind: Equatable, Sendable {
    case command(CommandPaletteCommandID)
    case asset(assetId: String, filePath: String?, mediaKind: MediaKind, isOnline: Bool)
    case fullLibrarySearch(query: String)
}

public struct CommandPaletteItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let section: CommandPaletteSection
    public let kind: CommandPaletteItemKind
    public let title: String
    public let subtitle: String?
    public let symbol: String
    public let shortcutHint: String?
    public let isEnabled: Bool
}

public struct CommandPaletteSectionGroup: Identifiable, Equatable, Sendable {
    public let section: CommandPaletteSection
    public let items: [CommandPaletteItem]
    public var id: String { section.id }
}

/// 隔离的全局 ⌘K 命令面板会话状态（仅面板自身订阅，不引发照片墙与后台任务重算）
@MainActor
@Observable
public final class CommandPaletteState {
    public var isPresented: Bool = false
    public var query: String = ""
    public var highlightedIndex: Int = 0
    public var openNonce: Int = 0
    public var groups: [CommandPaletteSectionGroup] = []
    public var flatItems: [CommandPaletteItem] = []

    public init() {}

    public var highlightedItem: CommandPaletteItem? {
        guard highlightedIndex >= 0, highlightedIndex < flatItems.count else { return nil }
        return flatItems[highlightedIndex]
    }

    public func moveHighlight(_ delta: Int) {
        guard !flatItems.isEmpty else { highlightedIndex = 0; return }
        highlightedIndex = (highlightedIndex + delta + flatItems.count) % flatItems.count
    }

    public func selectItem(id: String) {
        if let idx = flatItems.firstIndex(where: { $0.id == id }) { highlightedIndex = idx }
    }

    public func apply(groups newGroups: [CommandPaletteSectionGroup], resetSelection: Bool) {
        groups = newGroups
        flatItems = newGroups.flatMap(\.items)
        if flatItems.isEmpty || resetSelection || highlightedIndex >= flatItems.count {
            highlightedIndex = 0
        }
    }

    public func reset() {
        isPresented = false
        query = ""
        highlightedIndex = 0
    }
}

@MainActor
private enum CommandPaletteStateRegistry {
    private final class WeakBox {
        weak var store: AppStore?
        let state: CommandPaletteState
        init(store: AppStore, state: CommandPaletteState) { self.store = store; self.state = state }
    }

    private static var entries: [ObjectIdentifier: WeakBox] = [:]

    static func state(for store: AppStore) -> CommandPaletteState {
        let key = ObjectIdentifier(store)
        if let existing = entries[key], existing.store === store { return existing.state }
        entries = entries.filter { $0.value.store != nil }
        let created = CommandPaletteState()
        entries[key] = WeakBox(store: store, state: created)
        return created
    }
}

private struct CommandDescriptor {
    let id: CommandPaletteCommandID
    let section: CommandPaletteSection
    let title: String
    let subtitle: String?
    let symbol: String
    let shortcutHint: String?
    let keywords: [String]
    let isEnabled: Bool
}

private enum CommandPaletteMatcher {
    static func tokens(_ query: String) -> [String] {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
    }

    static func scoreCommand(_ desc: CommandDescriptor, tokens: [String]) -> Int? {
        let title = desc.title.lowercased()
        let subtitle = (desc.subtitle ?? "").lowercased()
        let keywords = desc.keywords.map { $0.lowercased() }
        var total = 0

        for token in tokens {
            var best = title.hasPrefix(token) ? 100 : (title.contains(token) ? 80 : 0)
            if !subtitle.isEmpty && subtitle.contains(token) { best = max(best, 44) }
            for kw in keywords {
                if kw == token { best = max(best, 76) }
                else if kw.hasPrefix(token) { best = max(best, 68) }
                else if kw.contains(token) { best = max(best, 52) }
                else if token.count >= 2, let sub = subsequenceScore(token, in: kw) { best = max(best, sub) }
            }
            if best == 0, token.count >= 2, let sub = subsequenceScore(token, in: title) { best = sub }
            guard best > 0 else { return nil }
            total += best
        }
        return total
    }

    static func scoreField(_ text: String, token: String, prefix: Int, contains: Int) -> Int {
        guard !text.isEmpty else { return 0 }
        let lower = text.lowercased()
        if lower.hasPrefix(token) { return prefix }
        return lower.contains(token) ? contains : 0
    }

    static func snippet(_ raw: String, around token: String, limit: Int = 38) -> String {
        let clean = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count > limit else { return clean }
        let startOffset = clean.lowercased().range(of: token).map { max(0, clean.distance(from: clean.startIndex, to: $0.lowerBound) - 10) } ?? 0
        let start = clean.index(clean.startIndex, offsetBy: startOffset)
        let end = clean.index(start, offsetBy: min(limit, clean.count - startOffset))
        return "\(startOffset > 0 ? "…" : "")\(clean[start..<end])\(end < clean.endIndex ? "…" : "")"
    }

    private static func subsequenceScore(_ needle: String, in haystack: String) -> Int? {
        guard !needle.isEmpty, needle.count <= haystack.count else { return nil }
        var idx = haystack.startIndex
        var gaps = 0
        var prev: String.Index?
        for ch in needle {
            guard let found = haystack[idx...].firstIndex(of: ch) else { return nil }
            if let prev { gaps += haystack.distance(from: haystack.index(after: prev), to: found) }
            prev = found
            idx = haystack.index(after: found)
        }
        return max(18, 38 - min(gaps * 2, 20))
    }
}

@MainActor
public extension AppStore {
    var commandPaletteState: CommandPaletteState {
        CommandPaletteStateRegistry.state(for: self)
    }

    func toggleCommandPalette(window: NSWindow? = nil) {
        if commandPaletteState.isPresented { closeCommandPalette(); return }
        let targetWindow = window ?? NSApp.keyWindow ?? NSApp.mainWindow
        guard launchPhase == .workspace, !triageState.isPresented, targetWindow?.attachedSheet == nil else { return }
        openCommandPalette()
    }

    func openCommandPalette(initialQuery: String = "") {
        guard launchPhase == .workspace, !triageState.isPresented else { return }
        let state = commandPaletteState
        state.query = initialQuery
        state.openNonce &+= 1
        refreshCommandPaletteResults(resetSelection: true)
        withAnimation(POTagsTheme.springEmerge) { state.isPresented = true }
    }

    func closeCommandPalette() {
        let state = commandPaletteState
        guard state.isPresented else { return }
        withAnimation(POTagsTheme.springRecede) { state.reset() }
    }

    func refreshCommandPaletteResults(resetSelection: Bool = true) {
        let state = commandPaletteState
        let trimmed = state.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let descriptors = buildCommandDescriptors()

        if trimmed.isEmpty {
            let nav = descriptors.filter { $0.section == .navigation }.map(makeCommandItem)
            let act = descriptors.filter { $0.section == .actions }.map(makeCommandItem)
            state.apply(groups: [
                CommandPaletteSectionGroup(section: .navigation, items: nav),
                CommandPaletteSectionGroup(section: .actions, items: act)
            ], resetSelection: resetSelection)
            return
        }

        let tokens = CommandPaletteMatcher.tokens(trimmed)
        var scoredCommands: [(score: Int, order: Int, item: CommandPaletteItem)] = []
        for (idx, desc) in descriptors.enumerated() {
            if let score = CommandPaletteMatcher.scoreCommand(desc, tokens: tokens) {
                scoredCommands.append((score, idx, makeCommandItem(desc)))
            }
        }
        scoredCommands.sort { $0.score != $1.score ? $0.score > $1.score : $0.order < $1.order }
        let matchedCommands: [CommandPaletteItem] = Array(scoredCommands.prefix(8).map(\.item))
        let matchedAssets = searchLoadedAssetsForPalette(tokens: tokens, limit: 8)

        var groups: [CommandPaletteSectionGroup] = []
        let navMatches = matchedCommands.filter { $0.section == .navigation }
        let actionMatches = matchedCommands.filter { $0.section == .actions }
        if !navMatches.isEmpty { groups.append(.init(section: .navigation, items: navMatches)) }
        if !actionMatches.isEmpty { groups.append(.init(section: .actions, items: actionMatches)) }
        if !matchedAssets.isEmpty { groups.append(.init(section: .assets, items: matchedAssets)) }
        groups.append(.init(section: .search, items: [
            CommandPaletteItem(
                id: "semantic-search:\(trimmed)", section: .search, kind: .fullLibrarySearch(query: trimmed),
                title: "在图库中语义搜索「\(trimmed)」", subtitle: "全文、标签、OCR 与画面内容",
                symbol: "magnifyingglass", shortcutHint: "↵", isEnabled: true
            )
        ]))
        state.apply(groups: groups, resetSelection: resetSelection)
    }

    func executeCommandPaletteItem(
        _ item: CommandPaletteItem,
        onOpenSettings: () -> Void,
        onOpenAsset: (String) -> Void
    ) {
        guard item.isEnabled else { return }
        closeCommandPalette()
        switch item.kind {
        case .command(let commandId):
            runCommandPaletteAction(commandId, onOpenSettings: onOpenSettings)
        case .asset(let assetId, _, _, _):
            openAssetFromCommandPalette(assetId: assetId, onOpenAsset: onOpenAsset)
        case .fullLibrarySearch(let query):
            closeStoryboard()
            if isLightboxOpen { lightboxAssetId = nil; isImmersivePreview = false }
            searchText = query
            switchToFullLibrarySearch()
        }
    }

    private func makeCommandItem(_ desc: CommandDescriptor) -> CommandPaletteItem {
        CommandPaletteItem(
            id: "cmd:\(desc.id.rawValue)", section: desc.section, kind: .command(desc.id),
            title: desc.title, subtitle: desc.subtitle, symbol: desc.symbol,
            shortcutHint: desc.shortcutHint, isEnabled: desc.isEnabled
        )
    }

    private func buildCommandDescriptors() -> [CommandDescriptor] {
        let isPaused = jobsState.status.globalPolicy == .paused
        let hasAssets = !cachedAllAssets.isEmpty || !assets.isEmpty
        let canInspect = launchPhase == .workspace && selection != .backgroundTasks && selection != .vault && !assets.isEmpty
        let vaultUnlocked = vaultState.isConfigured && !vaultState.isLocked

        return [
            .init(id: .navAllPhotos, section: .navigation, title: "全部照片", subtitle: "图库", symbol: "photo.on.rectangle.angled", shortcutHint: nil,
                  keywords: ["all", "photos", "gallery", "library", "qb", "zp", "quanbu", "zhaopian", "tuku", "照片"], isEnabled: true),
            .init(id: .navFavorites, section: .navigation, title: "个人收藏", subtitle: "图库", symbol: "heart", shortcutHint: nil,
                  keywords: ["favorites", "favorite", "fav", "liked", "star", "sc", "shoucang", "收藏", "喜欢"], isEnabled: true),
            .init(id: .navStoryboard, section: .navigation, title: "故事板", subtitle: "图库", symbol: "rectangle.3.group", shortcutHint: nil,
                  keywords: ["storyboard", "story", "memories", "curated", "gsb", "gushiban", "回忆", "策展"], isEnabled: true),
            .init(id: .navTriage, section: .navigation, title: "极速选片", subtitle: "工具", symbol: "square.stack.3d.up", shortcutHint: nil,
                  keywords: ["triage", "pick", "reject", "review", "fast", "jsqp", "xp", "xuanpian", "shaixuan", "选片"], isEnabled: hasAssets),
            .init(id: .navPlaces, section: .navigation, title: "地点地图", subtitle: "图库", symbol: "map", shortcutHint: nil,
                  keywords: ["places", "map", "location", "gps", "dd", "dt", "didian", "ditu", "地点", "地图"], isEnabled: true),
            .init(id: .navPeople, section: .navigation, title: "人物", subtitle: "图库", symbol: "person.2", shortcutHint: nil,
                  keywords: ["people", "person", "faces", "portrait", "rw", "renwu", "renlian", "人物", "人脸"], isEnabled: true),
            .init(id: .navVault, section: .navigation, title: "私密保险箱", subtitle: "工具", symbol: vaultUnlocked ? "lock.open" : "lock.fill", shortcutHint: nil,
                  keywords: ["vault", "private", "locked", "secret", "bxx", "sm", "baoxianxiang", "simi", "隐私", "保险箱"], isEnabled: true),
            .init(id: .navBackgroundTasks, section: .navigation, title: "后台活动", subtitle: "工具", symbol: "gauge.with.dots.needle.33percent", shortcutHint: nil,
                  keywords: ["tasks", "jobs", "background", "queue", "activity", "ht", "rw", "houtai", "renwu", "后台任务"], isEnabled: true),
            .init(id: .navRecent, section: .navigation, title: "最近导入", subtitle: "图库", symbol: "clock", shortcutHint: nil,
                  keywords: ["recent", "latest", "imported", "zj", "zuijin", "daoru", "最近", "导入"], isEnabled: true),
            .init(id: .openSettings, section: .actions, title: "打开设置", subtitle: nil, symbol: "gearshape", shortcutHint: "⌘,",
                  keywords: ["settings", "preferences", "config", "sz", "shezhi", "pianhao", "设置", "偏好"], isEnabled: true),
            .init(id: .refreshLibrary, section: .actions, title: "刷新图库", subtitle: nil, symbol: "arrow.clockwise", shortcutHint: nil,
                  keywords: ["refresh", "reload", "rescan", "sync", "sx", "shuaxin", "tuku", "刷新", "重载"], isEnabled: true),
            .init(id: .reclusterStoryboard, section: .actions, title: "重聚类故事板", subtitle: nil, symbol: "sparkles.rectangle.stack", shortcutHint: nil,
                  keywords: ["recluster", "rebuild", "cluster", "storyboard", "cjl", "chongjulei", "gushiban", "重聚类"], isEnabled: hasAssets),
            .init(id: .toggleBackgroundAnalysis, section: .actions, title: isPaused ? "恢复后台分析" : "暂停后台分析",
                  subtitle: isPaused ? "当前已暂停" : "当前调度中", symbol: isPaused ? "play.circle" : "pause.circle", shortcutHint: nil,
                  keywords: ["pause", "resume", "analysis", "background", "jobs", "zt", "hf", "zanting", "huifu", "暂停", "恢复"], isEnabled: true),
            .init(id: .toggleInspector, section: .actions, title: showInspector ? "隐藏检视器" : "显示检视器", subtitle: nil,
                  symbol: "sidebar.right", shortcutHint: "⌘I",
                  keywords: ["inspector", "info", "details", "metadata", "exif", "jsq", "jianshiqi", "检视器", "信息"], isEnabled: canInspect)
        ]
    }

    private func runCommandPaletteAction(_ commandId: CommandPaletteCommandID, onOpenSettings: () -> Void) {
        switch commandId {
        case .navAllPhotos: closeStoryboard(); selectDestination(.allPhotos)
        case .navFavorites: closeStoryboard(); selectDestination(.album("smart-favorites"))
        case .navStoryboard: openStoryboard()
        case .navTriage: closeStoryboard(); openTriage()
        case .navPlaces: closeStoryboard(); selectDestination(.places)
        case .navPeople: closeStoryboard(); selectDestination(.people)
        case .navVault: closeStoryboard(); selectDestination(.vault)
        case .navBackgroundTasks: closeStoryboard(); selectDestination(.backgroundTasks)
        case .navRecent: closeStoryboard(); selectDestination(.album("smart-recent"))
        case .openSettings: onOpenSettings()
        case .refreshLibrary:
            Task { [weak self] in
                guard let self else { return }
                await self.refreshAll()
                self.rebuildStoryboard(force: true)
                self.showSuccessToast("图库已刷新")
            }
        case .reclusterStoryboard:
            rebuildStoryboard(force: true)
            openStoryboard()
            showSuccessToast("故事板已重新聚类")
        case .toggleBackgroundAnalysis:
            let nextPolicy: JobPolicy = jobsState.status.globalPolicy == .paused ? .auto : .paused
            Task { [weak self] in await self?.setJobPolicy(nextPolicy) }
        case .toggleInspector:
            if !showInspector && selectionState.primarySelectedAssetId == nil, let firstId = assets.first?.assetId {
                selectionState.focusSingle(firstId)
            }
            withAnimation(POTagsTheme.springEmerge) { showInspector.toggle() }
        }
    }

    private func openAssetFromCommandPalette(assetId: String, onOpenAsset: (String) -> Void) {
        if assetIndexById[assetId] != nil && !storyboardState.isPresented { onOpenAsset(assetId); return }
        closeStoryboard()
        selectDestination(.allPhotos)
        if assetIndexById[assetId] != nil { openLightbox(assetId: assetId) }
        else { pendingLightboxAssetId = assetId }
    }

    private func searchLoadedAssetsForPalette(tokens: [String], limit: Int) -> [CommandPaletteItem] {
        let pool = cachedAllAssets.isEmpty ? assets : cachedAllAssets
        guard !pool.isEmpty, !tokens.isEmpty else { return [] }

        var scored: [(Int, CommandPaletteItem)] = []
        for asset in pool {
            let fields = extractSearchableAssetFields(asset)
            var total = 0
            var snippet: String?
            var matched = true

            for token in tokens {
                var best = CommandPaletteMatcher.scoreField(asset.primaryFilename, token: token, prefix: 96, contains: 76)
                var hitSnippet: String? = best > 0 ? asset.locationLabel : nil

                if let loc = asset.locationLabel {
                    let s = CommandPaletteMatcher.scoreField(loc, token: token, prefix: 78, contains: 62)
                    if s > best { best = s; hitSnippet = loc }
                }
                if !fields.note.isEmpty {
                    let s = CommandPaletteMatcher.scoreField(fields.note, token: token, prefix: 82, contains: 68)
                    if s > best { best = s; hitSnippet = "备注：\(CommandPaletteMatcher.snippet(fields.note, around: token))" }
                }
                if let tag = fields.tags.first(where: { $0.lowercased().contains(token) }) {
                    let s = tag.lowercased().hasPrefix(token) ? 84 : 66
                    if s > best { best = s; hitSnippet = "标签：\(tag)" }
                }
                if let person = fields.people.first(where: { $0.lowercased().contains(token) }) {
                    let s = person.lowercased().hasPrefix(token) ? 80 : 64
                    if s > best { best = s; hitSnippet = "人物：\(person)" }
                }
                if let ocr = asset.ocrTextSummary, !ocr.isEmpty {
                    let s = CommandPaletteMatcher.scoreField(ocr, token: token, prefix: 64, contains: 54)
                    if s > best { best = s; hitSnippet = "文字：\(CommandPaletteMatcher.snippet(ocr, around: token))" }
                }
                guard best > 0 else { matched = false; break }
                total += best
                if snippet == nil { snippet = hitSnippet }
            }

            guard matched else { continue }
            let previewPath = asset.isOnline ? fastPreviewPath(for: asset.assetId) : nil
            scored.append((total, CommandPaletteItem(
                id: "asset:\(asset.assetId)", section: .assets,
                kind: .asset(assetId: asset.assetId, filePath: previewPath, mediaKind: asset.mediaKind, isOnline: asset.isOnline),
                title: asset.primaryFilename,
                subtitle: snippet ?? asset.locationLabel ?? POTagsFormatters.displayDate(asset.capturedAt),
                symbol: asset.mediaKind.systemSymbol, shortcutHint: nil, isEnabled: true
            )))
        }

        return scored
            .sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1.title.localizedStandardCompare($1.1.title) == .orderedAscending }
            .prefix(limit)
            .map(\.1)
    }

    private func extractSearchableAssetFields(_ asset: AssetSummary) -> (note: String, tags: [String], people: [String]) {
        var note = ""
        var tags: [String] = []
        for signal in asset.signals ?? [] {
            let obj = signal.payloadJson?.objectValue
            if signal.extractorName == "user_tags" || signal.signalType == "user_tag" {
                if note.isEmpty, let raw = obj?["note"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                    note = raw
                }
                tags.append(contentsOf: obj?["tags"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            } else if signal.extractorName == "potags_auto_tags" {
                tags.append(contentsOf: obj?["tags"]?.arrayValue?.compactMap { $0.objectValue?["tag"]?.stringValue } ?? [])
            } else if signal.signalType == "exif_extended" {
                for det in obj?["detections"]?.arrayValue ?? [] {
                    if let zh = det.objectValue?["label_zh"]?.stringValue { tags.append(zh) }
                    if let en = det.objectValue?["label"]?.stringValue { tags.append(en) }
                }
            }
        }
        return (note, tags, peopleForAsset(asset.assetId).map(\.name))
    }
}
