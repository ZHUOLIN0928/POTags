import Foundation
import SwiftUI
import POTagsCore

/// 上下文限定搜索、一键切全库搜索，以及搜索命中侧边栏字段时自动展开并滚动定位
@MainActor
public extension AppStore {
    /// 当搜索词非空且当前处于特定页面或非全量搜索范围时，返回简洁的上下文范围提示文本
    var activeSearchScopeBannerLabel: String? {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }

        var parts: [String] = []
        switch selection {
        case .person(let pid):
            let name = people.first(where: { $0.personId == pid })?.name ?? "当前人物"
            parts.append("人物「\(name)」")
        case .album(let albumId):
            let title = smartAlbums.first(where: { $0.albumId == albumId })?.title
                ?? userAlbums.first(where: { $0.albumId == albumId })?.title
                ?? "当前相簿"
            parts.append("「\(title)」")
        case .people:
            parts.append("「人物」")
        case .places:
            parts.append("「地点」")
        default:
            break
        }

        if searchHighlightState.scope != .all {
            parts.append("仅「\(searchHighlightState.scope.rawValue)」")
        }

        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    /// 保留当前搜索关键词，一键解除页面/属性限定并切回全库完整搜索
    func switchToFullLibrarySearch() {
        let preservedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !preservedQuery.isEmpty else { return }
        withAnimation(POTagsTheme.springSelect) {
            selection = .allPhotos
            previousNonTaskDestination = .allPhotos
            searchHighlightState.scope = .all
            gridFilter.reset()
        }
        searchText = preservedQuery
        triggerAssetsRefresh()
    }

    /// 根据当前页面自动设定最符合直觉的默认搜索属性范围
    func applyDefaultSearchScope(for destination: SidebarDestination) {
        switch destination {
        case .people:
            searchHighlightState.scope = .people
        case .album("smart-has-ocr"), .album("smart-documents-receipts"):
            searchHighlightState.scope = .text
        default:
            searchHighlightState.scope = .all
        }
    }

    /// 检测某资产的搜索命中是否位于右侧检视器（备注/标签/字幕/OCR/EXIF），若是则返回应定位的检视器模块
    func matchedInspectorSectionForCurrentSearch(
        asset: AssetSummary,
        detail: AssetsDetailResult?
    ) -> InspectorSectionKind? {
        let q = searchHighlightState.activeQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nil }

        let match = searchHighlightState.match(for: asset.assetId)
        let channels = searchHighlightState.matchMetaByAssetId[asset.assetId]?.channels
            ?? asset.matchMeta?.channels
            ?? []

        // 若画面内已经有明确的人脸/物体/文字可视化高亮框，优先不强弹侧边栏；仅在命中侧边栏专属信息时自动展开定位
        let hasVisualBox = !(match?.matchedTextBlocks.isEmpty ?? true)
            || !(match?.matchedFaces.isEmpty ?? true)
            || !(match?.matchedObjects.isEmpty ?? true)

        if asset.mediaKind == .video {
            if !asset.videoSearchJumps.isEmpty || channels.contains("transcript") {
                return .videoTimeline
            }
        }

        let signals = detail?.signals ?? asset.signals ?? []
        let hasUserNoteOrTagHit = channels.contains("user_tag") || channels.contains("personal") || signals.contains { sig in
            guard sig.signalType == "user_tag" || sig.extractorName == "potags_user_tags" else { return false }
            if sig.textSummary?.lowercased().contains(q) == true { return true }
            if let note = sig.payloadJson?.objectValue?["note"]?.stringValue?.lowercased(), note.contains(q) { return true }
            if let tags = sig.payloadJson?.objectValue?["tags"]?.arrayValue?.compactMap(\.stringValue),
               tags.contains(where: { $0.lowercased().contains(q) }) {
                return true
            }
            return false
        }
        if hasUserNoteOrTagHit {
            return .personalTags
        }

        if hasVisualBox { return nil }

        if channels.contains("ocr") || asset.ocrTextSummary?.lowercased().contains(q) == true {
            return .ocrText
        }
        if match?.matchedBadges.contains(.metadata) == true
            || channels.contains("filename")
            || (asset.locationLabel?.lowercased().contains(q) == true)
            || (asset.displayCamera?.lowercased().contains(q) == true) {
            return .basicInfo
        }
        if match?.matchedBadges.contains(.person) == true || channels.contains("person") {
            return .peopleAndScene
        }
        return nil
    }

    /// 打开或切换搜索结果大图时，若命中位于侧边栏信息，自动展开右侧检视器并滚动至对应卡片
    func autoFocusInspectorIfSearchMatchedSidebar(assetId: String) {
        guard !searchHighlightState.activeQuery.isEmpty,
              let idx = assetIndexById[assetId],
              idx < assets.count else { return }
        let asset = assets[idx]
        let detail = selectionState.validDetail(for: assetId)
        guard let targetSection = matchedInspectorSectionForCurrentSearch(asset: asset, detail: detail) else {
            return
        }
        preferences.inspectorLayout.ensureVisible(targetSection)
        if !showInspector {
            withAnimation(POTagsTheme.springEmerge) {
                showInspector = true
            }
        }
        searchHighlightState.requestInspectorFocus(sectionId: targetSection.rawValue)
    }
}
