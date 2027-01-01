import SwiftUI
import POTagsCore

/// 快照值类型：让 `PhotoGridCell.Equatable` 在 `nonisolated static func ==` 中安全感知偏好徽标开关变化
struct PhotoGridBadgeFlags: Equatable, Sendable {
    let showMediaTypeBadge: Bool
    let showRawBadge: Bool
    let showFavoriteBadge: Bool
    let enableAIProvenance: Bool
    let showSourceBadge: Bool
}

/// 120Hz ProMotion 照片墙单元格：
/// - 默认浏览态零多选框；多选态彻底禁用单图拖拽防止误拖；
/// - 支持收藏、实况、视频时长、RAW 与 AI 来源角标按偏好独立显隐；
/// - 严格同心外描边选中环（内图 6pt + 2pt 间距 → 外环 8pt 同心圆角），零逐格 `.shadow()`。
struct PhotoGridCell: View, Equatable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(GridScrollActivityState.self) private var scrollActivity: GridScrollActivityState?
    @Environment(HeroTransitionState.self) private var heroState: HeroTransitionState?
    let item: AssetGridItem
    let thumbnailPixelSize: Int
    let selectionState: SelectionState
    let preferences: AppPreferences
    let badgeFlags: PhotoGridBadgeFlags
    let isViewingUserAlbum: Bool
    let isViewingPerson: Bool
    let isViewingPrivacyReview: Bool
    let isCompactCell: Bool
    let isSensitiveFlagged: Bool
    let vaultState: VaultState
    let searchMatch: AssetSearchMatch?
    let dragFileURLsProvider: () -> [URL]
    let onDragInteractionActive: (Bool) -> Void
    let onDragWillBegin: () -> Void
    let onPrimaryTap: () -> Void
    let onToggleSelect: () -> Void
    let onToggleFavorite: () -> Void
    let onOpenLightbox: () -> Void
    let onRevealInFinder: () -> Void
    let onExport: () -> Void
    let onRemoveFromAlbum: () -> Void
    let onRemoveFromPerson: (() -> Void)?
    let onMoveToVault: () -> Void
    let onMarkPrivacySafe: (() -> Void)?
    let addToAlbumMenu: () -> AnyView

    @ViewState private var isHovered: Bool = false
    @ViewState private var isDragSessionActive: Bool = false

    init(
        item: AssetGridItem,
        thumbnailPixelSize: Int,
        selectionState: SelectionState,
        preferences: AppPreferences,
        isViewingUserAlbum: Bool,
        isViewingPerson: Bool = false,
        isViewingPrivacyReview: Bool = false,
        isCompactCell: Bool = false,
        isSensitiveFlagged: Bool = false,
        vaultState: VaultState,
        searchMatch: AssetSearchMatch?,
        dragFileURLsProvider: @escaping () -> [URL],
        onDragInteractionActive: @escaping (Bool) -> Void,
        onDragWillBegin: @escaping () -> Void,
        onPrimaryTap: @escaping () -> Void,
        onToggleSelect: @escaping () -> Void,
        onToggleFavorite: @escaping () -> Void,
        onOpenLightbox: @escaping () -> Void,
        onRevealInFinder: @escaping () -> Void,
        onExport: @escaping () -> Void,
        onRemoveFromAlbum: @escaping () -> Void,
        onRemoveFromPerson: (() -> Void)? = nil,
        onMoveToVault: @escaping () -> Void = {},
        onMarkPrivacySafe: (() -> Void)? = nil,
        addToAlbumMenu: @escaping () -> AnyView
    ) {
        self.item = item
        self.thumbnailPixelSize = thumbnailPixelSize
        self.selectionState = selectionState
        self.preferences = preferences
        self.badgeFlags = PhotoGridBadgeFlags(
            showMediaTypeBadge: preferences.showMediaTypeBadge,
            showRawBadge: preferences.showRawBadge,
            showFavoriteBadge: preferences.showFavoriteBadge,
            enableAIProvenance: preferences.enableAIProvenance,
            showSourceBadge: preferences.showSourceBadge
        )
        self.isViewingUserAlbum = isViewingUserAlbum
        self.isViewingPerson = isViewingPerson
        self.isViewingPrivacyReview = isViewingPrivacyReview
        self.isCompactCell = isCompactCell
        self.isSensitiveFlagged = isSensitiveFlagged
        self.vaultState = vaultState
        self.searchMatch = searchMatch
        self.dragFileURLsProvider = dragFileURLsProvider
        self.onDragInteractionActive = onDragInteractionActive
        self.onDragWillBegin = onDragWillBegin
        self.onPrimaryTap = onPrimaryTap
        self.onToggleSelect = onToggleSelect
        self.onToggleFavorite = onToggleFavorite
        self.onOpenLightbox = onOpenLightbox
        self.onRevealInFinder = onRevealInFinder
        self.onExport = onExport
        self.onRemoveFromAlbum = onRemoveFromAlbum
        self.onRemoveFromPerson = onRemoveFromPerson
        self.onMoveToVault = onMoveToVault
        self.onMarkPrivacySafe = onMarkPrivacySafe
        self.addToAlbumMenu = addToAlbumMenu
    }

    nonisolated static func == (lhs: PhotoGridCell, rhs: PhotoGridCell) -> Bool {
        lhs.item == rhs.item
            && lhs.thumbnailPixelSize == rhs.thumbnailPixelSize
            && lhs.badgeFlags == rhs.badgeFlags
            && lhs.isViewingUserAlbum == rhs.isViewingUserAlbum
            && lhs.isViewingPerson == rhs.isViewingPerson
            && lhs.isViewingPrivacyReview == rhs.isViewingPrivacyReview
            && lhs.isCompactCell == rhs.isCompactCell
            && lhs.isSensitiveFlagged == rhs.isSensitiveFlagged
            && lhs.searchMatch == rhs.searchMatch
    }

    var body: some View {
        let shouldHoverZoom = isHovered && !reduceMotion && !(scrollActivity?.isFastScrolling ?? false)
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                SensitiveMediaContent(assetId: item.assetId, isFlagged: isSensitiveFlagged, isCompact: isCompactCell, vaultState: vaultState) {
                    AsyncThumbnailView(
                        filePath: item.thumbnailPath ?? item.filePath,
                        mediaKind: item.thumbnailPath == nil ? item.mediaKind : .photo,
                        isOnline: item.thumbnailPath != nil || item.isOnline,
                        maxPixelSize: thumbnailPixelSize,
                        fallbackPixelSize: thumbnailPixelSize > 360 ? 360 : nil
                    )
                    .scaleEffect(shouldHoverZoom ? 1.018 : 1.0)
                    .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: shouldHoverZoom)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay {
                if let heroState {
                    HeroCellFrameObserver(assetId: item.assetId, heroState: heroState)
                }
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 5) {
                    SelectionCheckButton(
                        assetId: item.assetId,
                        selectionState: selectionState,
                        token: selectionState.token(for: item.assetId),
                        onToggle: onToggleSelect
                    )
                    let liveHighlighted = searchMatch?.matchedBadges.contains(.livePhoto) == true
                    if ((!isCompactCell || isHovered) && preferences.showMediaTypeBadge && item.mediaKind == .livePhoto) || liveHighlighted {
                        badgePill(highlighted: liveHighlighted) {
                            Image(systemName: "livephoto")
                                .font(POTagsTheme.iconMicro)
                        }
                    }
                    let rawHighlighted = searchMatch?.matchedBadges.contains(.raw) == true
                    if ((!isCompactCell || isHovered) && preferences.showRawBadge && item.isRaw) || rawHighlighted {
                        badgePill(highlighted: rawHighlighted) {
                            Text("RAW")
                                .font(POTagsTheme.fontMicro)
                        }
                    }
                }
                .padding(6)
            }
            .overlay(alignment: .topTrailing) {
                let aiHighlighted = searchMatch?.matchedBadges.contains(.ai) == true
                if aiHighlighted || ((!isCompactCell || isHovered) && preferences.enableAIProvenance
                    && preferences.showSourceBadge
                    && (item.aiProvenanceKind == .aiGenerated || item.aiProvenanceKind == .aiAssisted)) {
                    badgePill(highlighted: aiHighlighted) {
                        Image(systemName: "sparkles")
                            .font(POTagsTheme.iconMicro)
                    }
                    .padding(6)
                }
            }
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 4) {
                    let favHighlighted = searchMatch?.matchedBadges.contains(.favorite) == true
                    if favHighlighted || ((!isCompactCell || isHovered) && preferences.showFavoriteBadge && item.isFavorite) || isHovered {
                        Button(action: onToggleFavorite) {
                            Image(systemName: item.isFavorite ? "heart.fill" : "heart")
                                .font(POTagsTheme.iconSmall)
                                .foregroundStyle(
                                    favHighlighted
                                        ? POTagsTheme.searchHighlightInk
                                        : (item.isFavorite ? Color.red : Color.white)
                                )
                                .symbolEffect(.bounce, value: item.isFavorite)
                        }
                        .buttonStyle(GhostIconButtonStyle(size: 26, filledBackground: !favHighlighted))
                        .background(favHighlighted ? Circle().fill(POTagsTheme.searchHighlightYellow) : nil)
                        .help(item.isFavorite ? "取消收藏" : "收藏")
                        .transition(.opacity)
                    }
                    let offlineHighlighted = searchMatch?.matchedBadges.contains(.offline) == true
                    if !item.isOnline {
                        badgePill(highlighted: offlineHighlighted) {
                            Image(systemName: "externaldrive.badge.minus")
                                .font(POTagsTheme.iconMicro)
                        }
                    }
                    if let match = searchMatch,
                       match.matchedBadges.contains(.ocrText) || match.matchedBadges.contains(.person) || match.matchedBadges.contains(.object) || match.matchedBadges.contains(.semantic) {
                        let hitSymbol: String = match.matchedBadges.contains(.person)
                            ? "person.fill"
                            : (match.matchedBadges.contains(.object)
                                ? "viewfinder"
                                : (match.matchedBadges.contains(.semantic) ? "sparkle.magnifyingglass" : "text.viewfinder"))
                        badgePill(highlighted: true) {
                            HStack(spacing: 3) {
                                Image(systemName: hitSymbol)
                                    .font(POTagsTheme.iconMicro)
                                if let label = match.highlightPillText, !label.isEmpty {
                                    Text(label)
                                        .font(POTagsTheme.fontMicro)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .frame(maxWidth: 112, alignment: .leading)
                    }
                }
                .padding(6)
            }
            .overlay(alignment: .bottomTrailing) {
                let videoHighlighted = searchMatch?.matchedBadges.contains(.video) == true
                if (preferences.showMediaTypeBadge && item.mediaKind == .video) || videoHighlighted {
                    badgePill(highlighted: videoHighlighted) {
                        HStack(spacing: 3) {
                            Image(systemName: "play.fill")
                                .font(POTagsTheme.iconMicro)
                            if let duration = POTagsFormatters.videoDuration(item.durationMs) {
                                Text(duration)
                                    .font(POTagsTheme.fontMicro)
                                    .monospacedDigit()
                            }
                        }
                    }
                    .padding(6)
                }
            }
            .padding(1)
            .overlay {
                // 仅对当前悬停或正在拖拽的单格挂载 AppKit 原生拖拽源（滚动期 0 个 NSView 桥接开销！）
                if isHovered || isDragSessionActive {
                    CellDragTriggerHost(
                        selectionState: selectionState, token: selectionState.token(for: item.assetId),
                        urlsProvider: dragFileURLsProvider,
                        onDragInteractionActive: { active in isDragSessionActive = active; onDragInteractionActive(active) },
                        onDragWillBegin: onDragWillBegin, onPrimaryClick: onPrimaryTap
                    )
                }
            }
            .overlay {
                SelectionRingOverlay(selectionState: selectionState, token: selectionState.token(for: item.assetId), isHovered: isHovered)
            }
            .modifier(HeroCellHiddenSourceModifier(assetId: item.assetId, heroState: heroState))
            .contentShape(Rectangle())
            .onDisappear {
                if heroState?.hoveredAssetId == item.assetId {
                    heroState?.hoveredAssetId = nil
                }
                heroState?.removeCellFrame(for: item.assetId)
            }
            .onHover { hovering in
                isHovered = hovering
                if hovering {
                    heroState?.hoveredAssetId = item.assetId
                } else if heroState?.hoveredAssetId == item.assetId {
                    heroState?.hoveredAssetId = nil
                }
            }
            .onTapGesture(perform: onPrimaryTap)
            .contextMenu {
                PhotoGridCellContextMenu(
                    item: item, selectionState: selectionState, isViewingUserAlbum: isViewingUserAlbum,
                    isViewingPerson: isViewingPerson, isViewingPrivacyReview: isViewingPrivacyReview,
                    onOpenLightbox: onOpenLightbox, onToggleFavorite: onToggleFavorite, onToggleSelect: onToggleSelect,
                    onRemoveFromAlbum: onRemoveFromAlbum, onRemoveFromPerson: onRemoveFromPerson,
                    onMoveToVault: onMoveToVault, onMarkPrivacySafe: onMarkPrivacySafe,
                    onRevealInFinder: onRevealInFinder, onExport: onExport, addToAlbumMenu: addToAlbumMenu
                )
            }
    }

    private func badgePill<Content: View>(highlighted: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        content()
            .foregroundStyle(highlighted ? POTagsTheme.searchHighlightInk : Color.white)
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(Capsule(style: .continuous).fill(highlighted ? POTagsTheme.searchHighlightYellow : Color.black.opacity(0.52)))
    }
}

/// 隔离的单格敏感内容模糊叶视图：仅在 `isFlagged` 为真时读取单格令牌，切换小眼睛绝不牵连网格重算。
private struct SensitiveMediaContent<Content: View>: View {
    let assetId: String; let isFlagged: Bool; let isCompact: Bool; let vaultState: VaultState
    @ViewBuilder let content: () -> Content
    var body: some View {
        let blurred = isFlagged && !vaultState.revealToken(for: assetId).isRevealed
        content().blur(radius: blurred ? (isCompact ? 14 : 22) : 0)
            .overlay { if blurred { SensitiveGridCellOverlay(isCompact: isCompact) } }
    }
}

/// 隔离的悬停单格原生多文件拖拽宿主：仅在鼠标悬停或拖拽期间挂载 AppKit NSView，滚动零桥接开销
private struct CellDragTriggerHost: View {
    let selectionState: SelectionState; let token: AssetSelectionToken
    let urlsProvider: () -> [URL]; let onDragInteractionActive: (Bool) -> Void
    let onDragWillBegin: () -> Void; let onPrimaryClick: () -> Void
    var body: some View {
        if !selectionState.isMultiSelectMode || token.isSelected {
            MultiFileDragTriggerOverlay(
                urlsProvider: urlsProvider, onDragInteractionActive: onDragInteractionActive,
                onDragWillBegin: onDragWillBegin, onPrimaryClick: onPrimaryClick
            )
        }
    }
}

/// 隔离的多选复选圆点：仅在用户显式进入多选模式时出现，且通过单格 `token` 实现 O(1) 精准失效
private struct SelectionCheckButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let assetId: String; let selectionState: SelectionState; let token: AssetSelectionToken; let onToggle: () -> Void
    var body: some View {
        Group {
            if selectionState.isMultiSelectMode {
                let isSelected = token.isSelected
                Button(action: onToggle) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(POTagsTheme.iconRegular)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.white.opacity(0.92))
                        .background(Circle().fill(isSelected ? Color.white : Color.black.opacity(0.32)))
                        .symbolEffect(.bounce, value: isSelected)
                }
                .buttonStyle(GhostIconButtonStyle(size: 24))
                .help(isSelected ? "取消选择" : "选择此项")
                .transition(.opacity)
            }
        }
        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: selectionState.isMultiSelectMode)
    }
}

/// 隔离的同心外描边选中环（通过单格 `token` 实现 O(1) 失效，选中某张图零牵连其余可见格）
private struct SelectionRingOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    let selectionState: SelectionState; let token: AssetSelectionToken; let isHovered: Bool
    var body: some View {
        let isSelected = selectionState.isMultiSelectMode && token.isSelected
        RoundedRectangle(cornerRadius: 5, style: .continuous)
            .strokeBorder(
                isSelected ? Color.accentColor : (isHovered ? POTagsTheme.primaryText(for: colorScheme).opacity(0.20) : Color.clear),
                lineWidth: isSelected ? 2.0 : 1.0
            )
            .allowsHitTesting(false)
    }
}

/// 隔离的 Hero 坐标采集器：写入非观测字典，零 SwiftUI 重绘开销，覆盖所有可见单元格
private struct HeroCellFrameObserver: View {
    let assetId: String; let heroState: HeroTransitionState
    var body: some View {
        Color.clear.allowsHitTesting(false)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("potagsWindowRoot")) } action: {
                heroState.recordCellFrame($0, for: assetId)
            }
    }
}

/// 隔离的源单元格隐藏修饰器：仅当该资产正由 QuickLook 或 Hero 浮层接管时隐藏原位（避免重影）
private struct HeroCellHiddenSourceModifier: ViewModifier {
    let assetId: String; let heroState: HeroTransitionState?
    func body(content: Content) -> some View {
        content.opacity(heroState?.hiddenSourceAssetId == assetId ? 0 : 1)
    }
}
