import SwiftUI
import AppKit
import POTagsCore

/// 传统 Apple Photos 无边界沉浸照片墙：
/// - 柔和深炭灰画布 + 顶部渐进模糊与拖拽保护区 + 隐形悬停滚动条；
/// - 支持 Ctrl/⌘ + 滚轮与双指捏合实时缩放网格密度；消除初始加载从左下角弹出的布局动画。
public struct PhotoGridView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(HeroTransitionState.self) private var heroState: HeroTransitionState?
    @Environment(GridScrollActivityState.self) private var scrollActivity: GridScrollActivityState?
    @Bindable var store: AppStore
    let onBackFromPerson: (() -> Void)?
    let leadingSafeInset: CGFloat

    @ViewState private var estimatedColumns: Int = 5
    @ViewState private var containerWidth: CGFloat = 1040
    @ViewState private var pinchStartSize: Double?
    @ViewState private var pinchVisualScale: CGFloat = 1.0
    @ViewState private var zoomMorphScale: CGFloat = 1.0
    @ViewState private var stickyHeaderState = GridStickyHeaderState()
    @ViewState private var anchorTracker = GridScrollAnchorTracker()
    @ViewState private var lastZoomStepAt: CFAbsoluteTime = 0
    @ViewState private var filterFadeOpacity: Double = 1.0
    @ViewState private var layoutMetrics = PhotoGridLayoutMetrics()
    @ViewState private var marqueeOverlay = MarqueeOverlayState()
    @ViewState private var marqueeStart: CGPoint?
    @ViewState private var marqueeSuppressed: Bool = false
    @ViewState private var isNativeDragLocked: Bool = false
    @ViewState private var marqueeBaseSelection: Set<String> = []
    @ViewState private var lastMarqueeIds: Set<String> = []
    @ViewState private var isSearchOrbExpanded: Bool = false
    @ViewState private var displayedGridLimit: Int = 400
    @FocusState private var isGridFocused: Bool

    public init(store: AppStore, onBackFromPerson: (() -> Void)? = nil, leadingSafeInset: CGFloat = 0) {
        self.store = store; self.onBackFromPerson = onBackFromPerson; self.leadingSafeInset = leadingSafeInset
    }

    private var activePersonId: String? {
        if case .person(let pid) = store.selection { return pid }
        return nil
    }

    private func columnCount(for itemSize: Double, width: CGFloat? = nil) -> Int {
        max(2, Int((max(240, (width ?? containerWidth) - 20) + 2) / (itemSize + 2)))
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 2), count: columnCount(for: store.gridItemSize))
    }

    public var body: some View {
        ZStack(alignment: .top) {
            POTagsTheme.canvas(for: colorScheme)
                .ignoresSafeArea()
                .onTapGesture {
                    store.selectionState.clear()
                }

            let emptyQuery = store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !store.gridFilter.isActive
            let isFavoritesView = store.selection == .album("smart-favorites") && emptyQuery
            let isDuplicatesGroupedView = store.selection == .album("smart-duplicates") && emptyQuery && !store.gridItems.isEmpty
            let isPrivacyReviewView = store.selection == .album("smart-privacy-review") && emptyQuery
            let hasFavoritePeople = isFavoritesView && !store.favoritePeople.isEmpty
            let hasTopBanner = hasFavoritePeople || (isPrivacyReviewView && !store.gridItems.isEmpty)
            let isCompactCell = store.gridItemSize < 110

            if store.gridItems.isEmpty && !hasFavoritePeople && store.isLoadingAssets {
                ProgressView()
                    .controlSize(.regular)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.gridItems.isEmpty && !hasFavoritePeople {
                VStack(spacing: 0) {
                    PhotoGridEmptyStateView(store: store, onBackFromPerson: onBackFromPerson)
                    PhotoGridScopedSearchFooter(store: store)
                }
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            if hasFavoritePeople {
                                FavoritePeopleStripView(store: store)
                                    .padding(.top, 76)
                                if !store.gridItems.isEmpty {
                                    Text("收藏的照片")
                                        .font(POTagsTheme.fontTitle3)
                                        .foregroundStyle(.primary)
                                        .padding(.horizontal, 12)
                                        .padding(.bottom, 10)
                                }
                            } else if isPrivacyReviewView && !store.gridItems.isEmpty {
                                PrivacyReviewHeaderStrip(
                                    itemCount: store.gridItems.count,
                                    vaultState: store.vaultState,
                                    onSelectAll: { store.selectAllGridAssets() }
                                )
                            }

                            if isDuplicatesGroupedView {
                                DuplicateGroupsGridView(
                                    store: store, columns: columns, stickyHeaderState: stickyHeaderState,
                                    dragURLsProvider: { dragURLs(for: $0) }, onPrimaryTap: { handlePrimaryTap(assetId: $0) },
                                    onToggleSelect: { isGridFocused = true; store.handleGridSelection(assetId: $0, commandPressed: true, shiftPressed: false) },
                                    onDragInteractionActive: { handleDragInteractionActive($0) }, onDragWillBegin: { cancelMarquee() }
                                )
                            } else if store.preferences.groupByMonth && !store.gridItems.isEmpty {
                                let activeSearchMatches = store.searchHighlightState.activeQuery.isEmpty ? nil : store.searchHighlightState.matchesByAssetId
                                PhotoGridMonthGroupedView(
                                    store: store, columns: columns, hasTopBanner: hasTopBanner,
                                    isViewingUserAlbum: store.isViewingUserAlbum, isViewingPrivacyReview: isPrivacyReviewView,
                                    isCompactCell: isCompactCell, currentPersonId: activePersonId,
                                    activeSearchMatches: activeSearchMatches, dragURLsProvider: { dragURLs(for: $0) },
                                    onDragInteractionActive: { handleDragInteractionActive($0) },
                                    onDragWillBegin: { cancelMarquee() }, onPrimaryTap: { handlePrimaryTap(assetId: $0) },
                                    onToggleSelect: { isGridFocused = true; store.handleGridSelection(assetId: $0, commandPressed: true, shiftPressed: false) },
                                    stickyHeaderState: stickyHeaderState,
                                    anchorTracker: anchorTracker
                                )
                                .scaleEffect(reduceMotion ? 1.0 : (pinchVisualScale * zoomMorphScale), anchor: .center)
                                .opacity(filterFadeOpacity)
                                .transition(.opacity)
                            } else if !store.gridItems.isEmpty {
                                let isViewingUserAlbum = store.isViewingUserAlbum
                                let currentPersonId = activePersonId
                                let thumbBucket = store.thumbnailBucketPixelSize
                                let blurEnabled = store.preferences.enableSensitiveContentBlur
                                let vaultState = store.vaultState
                                let activeSearchMatches = store.searchHighlightState.activeQuery.isEmpty
                                    ? nil
                                    : store.searchHighlightState.matchesByAssetId
                                let gridCols = columns
                                let visibleItems = store.gridItems.prefix(displayedGridLimit)
                                let expandThreshold = max(0, visibleItems.count - 80)
                                LazyVGrid(columns: gridCols, spacing: 2) {
                                    ForEach(visibleItems) { item in
                                        PhotoGridCell(
                                            item: item, thumbnailPixelSize: thumbBucket, selectionState: store.selectionState,
                                            preferences: store.preferences, isViewingUserAlbum: isViewingUserAlbum,
                                            isViewingPerson: currentPersonId != nil, isViewingPrivacyReview: isPrivacyReviewView,
                                            isCompactCell: isCompactCell,
                                            isSensitiveFlagged: blurEnabled && item.isSensitiveBlurred, vaultState: vaultState,
                                            searchMatch: activeSearchMatches?[item.assetId],
                                            dragFileURLsProvider: { dragURLs(for: item) },
                                            onDragInteractionActive: { handleDragInteractionActive($0) },
                                            onDragWillBegin: { cancelMarquee() },
                                            onPrimaryTap: { handlePrimaryTap(assetId: item.assetId) },
                                            onToggleSelect: { isGridFocused = true; store.handleGridSelection(assetId: item.assetId, commandPressed: true, shiftPressed: false) },
                                            onToggleFavorite: { Task { await store.toggleFavorite(assetId: item.assetId) } },
                                            onOpenLightbox: { openLightboxWithHeroIfAvailable(assetId: item.assetId) },
                                            onRevealInFinder: { Task { await store.revealInFinder(assetId: item.assetId) } },
                                            onExport: { if !store.selectionState.isSelected(item.assetId) { store.selectionState.selectSingle(item.assetId) }; store.exportInitialTab = 0; store.showExportSheet = true },
                                            onRemoveFromAlbum: { Task { await store.removeAssetsFromCurrentAlbum(contextTargets(for: item.assetId)) } },
                                            onRemoveFromPerson: currentPersonId.map { pid in { Task { await store.unassignAssetFromPerson(assetId: item.assetId, personId: pid) } } },
                                            onMoveToVault: { Task { await store.requestMoveAssetsToVault(contextTargets(for: item.assetId)) } },
                                            onMarkPrivacySafe: isPrivacyReviewView ? { Task { await store.markAssetsPrivacySafe(contextTargets(for: item.assetId)) } } : nil,
                                            addToAlbumMenu: { AnyView(LazyAddToAlbumMenu(store: store, fallbackAssetId: item.assetId)) }
                                        )
                                        .equatable()
                                        .id(item.assetId)
                                        .onAppear {
                                            anchorTracker.markAppeared(item.assetId)
                                            store.prefetchDirectionallyAround(assetId: item.assetId, isScrollingDown: stickyHeaderState.currentScrollDirectionIsDown)
                                            // One extension per page, even if many cells appear together.
                                            if displayedGridLimit == visibleItems.count,
                                               visibleItems.count < store.gridItems.count,
                                               let idx = store.assetIndexById[item.assetId], idx >= expandThreshold {
                                                displayedGridLimit = min(store.gridItems.count, visibleItems.count + 400)
                                            }
                                        }
                                        .onDisappear { anchorTracker.markDisappeared(item.assetId) }
                                    }
                                }
                                .transaction { $0.animation = nil }
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("photoGridSpace")) } action: { rect in
                                    if rect.width > 120 {
                                        layoutMetrics.gridOrigin = rect.origin; layoutMetrics.gridWidth = rect.width
                                        layoutMetrics.columnCount = max(2, Int((rect.width + 2) / (store.gridItemSize + 2)))
                                    }
                                }
                                .scaleEffect(reduceMotion ? 1.0 : (pinchVisualScale * zoomMorphScale), anchor: .center)
                                .opacity(filterFadeOpacity).padding(.horizontal, 10)
                                .padding(.top, hasTopBanner ? 0 : 84).padding(.bottom, 76).transition(.opacity)
                            }
                            PhotoGridScopedSearchFooter(store: store)
                        }
                        .animation(POTagsTheme.springSelect, value: store.preferences.groupByMonth)
                        .overlay { MarqueeSelectionBoxOverlay(state: marqueeOverlay) }
                        .coordinateSpace(name: "photoGridSpace")
                        .contentShape(Rectangle())
                        .simultaneousGesture(store.selectionState.isMultiSelectMode && !store.preferences.groupByMonth ? marqueeSelectionGesture : nil)
                    }
                    .onScrollGeometryChange(for: CGFloat.self) { geo in
                        geo.contentOffset.y + geo.contentInsets.top
                    } action: { _, newOffsetY in
                        stickyHeaderState.updateScrollGeometry(
                            scrollOffsetY: newOffsetY,
                            isFlatGrid: !store.preferences.groupByMonth && !isDuplicatesGroupedView && !store.gridItems.isEmpty,
                            anchorTracker: anchorTracker, assets: store.assets, indexById: store.assetIndexById,
                            topThreshold: hasTopBanner ? 110.0 : 32.0
                        )
                    }
                    .coordinateSpace(name: "photoGridViewport")
                    .simultaneousGesture(gridPinchGesture)
                    .background(ZStack {
                        GridCtrlScrollZoomMonitor(isActive: !store.isLightboxOpen) { handleScrollZoomStep(delta: $0) }
                        if let scrollActivity { GridScrollActivityMonitor(scrollActivity: scrollActivity) }
                    }.allowsHitTesting(false))
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                        guard !store.isLightboxOpen, width > 120 else { return }
                        if abs(containerWidth - width) > 1 { containerWidth = width }
                        let cols = columnCount(for: store.gridItemSize, width: width)
                        if cols != estimatedColumns { estimatedColumns = cols }
                    }
                    .onChange(of: store.selectionState.isMultiSelectMode) { _, active in
                        if !active { cancelMarquee(); isNativeDragLocked = false }
                    }
                    .onChange(of: store.filterFadeNonce) { _, _ in
                        var instant = Transaction(); instant.disablesAnimations = true
                        withTransaction(instant) { filterFadeOpacity = 0.84 }
                        withAnimation(POTagsTheme.springHover) { filterFadeOpacity = 1.0 }
                    }
                    .onChange(of: store.gridItemSize) { oldSize, newSize in
                        let oldCols = columnCount(for: oldSize), newCols = columnCount(for: newSize)
                        let anchorId = anchorTracker.topAnchorId(
                            preferred: heroState?.hoveredAssetId ?? store.selectionState.primarySelectedAssetId,
                            indexById: store.assetIndexById
                        )
                        if let anchorId {
                            Task { @MainActor in
                                await Task.yield()
                                proxy.scrollTo(anchorId, anchor: .top)
                            }
                        }
                        guard oldCols != newCols, !reduceMotion else { return }
                        var instant = Transaction(); instant.disablesAnimations = true
                        withTransaction(instant) { zoomMorphScale = newCols < oldCols ? 0.965 : 1.035; filterFadeOpacity = 0.92 }
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.92)) { zoomMorphScale = 1.0; filterFadeOpacity = 1.0 }
                    }
                    .onChange(of: store.gridRefreshNonce) { _, _ in displayedGridLimit = 400; stickyHeaderState.reset(); anchorTracker.reset() }
                    .onChange(of: store.preferences.groupByMonth) { _, enabled in if !enabled { stickyHeaderState.reset() } }
                    .onChange(of: store.selection) { _, _ in stickyHeaderState.reset(); anchorTracker.reset() }
                    .onChange(of: store.selectionState.primarySelectedAssetId) { _, newId in
                        guard let newId, !store.isLightboxOpen, marqueeStart == nil else { return }
                        if let idx = store.assetIndexById[newId], idx >= displayedGridLimit {
                            displayedGridLimit = min(store.gridItems.count, idx + 200)
                        }
                        guard heroState?.quickLookAssetId == nil else { return }
                        withAnimation(POTagsTheme.springHover) { proxy.scrollTo(newId) }
                    }
                    .nativeSoftTopEdgeBlur()
                    .forceOverlayScrollbars(topInset: 64)
                    .focusable()
                    .focused($isGridFocused)
                    .focusEffectDisabled()
                    .onKeyPress(.leftArrow) { store.moveSelection(delta: -1); return .handled }
                    .onKeyPress(.rightArrow) { store.moveSelection(delta: 1); return .handled }
                    .onKeyPress(.upArrow) { store.moveSelection(delta: -estimatedColumns); return .handled }
                    .onKeyPress(.downArrow) { store.moveSelection(delta: estimatedColumns); return .handled }
                    .onKeyPress(.return) { openPrimarySelectedInLightbox() }
                    .onKeyPress(characters: CharacterSet(charactersIn: "fF")) { _ in
                        guard let id = store.selectionState.primarySelectedAssetId else { return .ignored }
                        Task { await store.toggleFavorite(assetId: id) }
                        return .handled
                    }
                    .onKeyPress(.escape) {
                        guard store.selectionState.isMultiSelectMode else { return .ignored }
                        withAnimation(POTagsTheme.springRecede) { store.selectionState.exitMultiSelect() }; return .handled
                    }
                    .onKeyPress(.delete) {
                        guard store.isViewingUserAlbum, !store.selectionState.selectedAssetIds.isEmpty else { return .ignored }
                        Task { await store.removeAssetsFromCurrentAlbum(Array(store.selectionState.selectedAssetIds)) }; return .handled
                    }
                }
            }

            // Progressive Edge Blur + Window Drag Guard + Floating Header Bar
            ZStack(alignment: .top) {
                ProgressiveTopEdgeBlur(height: 92)
                PhotoGridHeaderBar(
                    store: store, onBackFromPerson: onBackFromPerson, leadingSafeInset: leadingSafeInset,
                    stickyHeaderState: stickyHeaderState,
                    isStickyMonthEnabled: !isDuplicatesGroupedView && !store.gridItems.isEmpty,
                    containerWidth: containerWidth
                )
            }

            PhotoGridBottomDock(
                store: store,
                containerWidth: containerWidth,
                isSearchOrbExpanded: $isSearchOrbExpanded
            )
        }
    }

    private func contextTargets(for assetId: String) -> [String] {
        store.selectionState.isSelected(assetId) ? Array(store.selectionState.selectedAssetIds) : [assetId]
    }

    private func openLightboxWithHeroIfAvailable(assetId: String) {
        if let heroState { heroState.openLightboxWithHero(assetId: assetId, store: store, reduceMotion: reduceMotion) }
        else { store.openLightbox(assetId: assetId) }
    }

    private func openPrimarySelectedInLightbox() -> KeyPress.Result {
        guard let id = store.selectionState.primarySelectedAssetId else { return .ignored }
        openLightboxWithHeroIfAvailable(assetId: id)
        return .handled
    }

    private func handleDragInteractionActive(_ active: Bool) {
        isNativeDragLocked = active
        if active { cancelMarquee(); marqueeSuppressed = true } else { marqueeSuppressed = false }
    }

    private func cancelMarquee() {
        marqueeStart = nil; marqueeOverlay.rect = nil; marqueeSuppressed = false; marqueeBaseSelection.removeAll(); lastMarqueeIds.removeAll()
    }

    private var marqueeSelectionGesture: some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("photoGridSpace"))
            .onChanged { value in
                if isNativeDragLocked { marqueeSuppressed = true; marqueeStart = nil; marqueeOverlay.rect = nil; return }
                let items = store.gridItems
                if marqueeStart == nil && !marqueeSuppressed {
                    layoutMetrics.columnCount = max(2, Int((layoutMetrics.gridWidth + 2) / (store.gridItemSize + 2)))
                    if let hitIdx = layoutMetrics.index(at: value.startLocation, itemCount: items.count),
                       store.selectionState.isSelected(items[hitIdx].assetId) { marqueeSuppressed = true; return }
                    marqueeStart = value.startLocation
                    let flags = NSApp.currentEvent?.modifierFlags ?? []
                    marqueeBaseSelection = (flags.contains(.shift) || flags.contains(.command)) ? store.selectionState.selectedAssetIds : []
                    lastMarqueeIds = marqueeBaseSelection.isEmpty ? store.selectionState.selectedAssetIds : []
                }
                guard !marqueeSuppressed, let start = marqueeStart else { return }
                let cur = value.location
                let box = CGRect(x: min(start.x, cur.x), y: min(start.y, cur.y), width: abs(cur.x - start.x), height: abs(cur.y - start.y))
                marqueeOverlay.rect = box
                let inBox = Set(layoutMetrics.indices(intersecting: box, itemCount: items.count).map { items[$0].assetId })
                let added = inBox.filter { !lastMarqueeIds.contains($0) && !marqueeBaseSelection.contains($0) }
                let removed = lastMarqueeIds.filter { !inBox.contains($0) && !marqueeBaseSelection.contains($0) }
                if !added.isEmpty || !removed.isEmpty {
                    store.selectionState.applyMarqueeDelta(added: Array(added), removed: Array(removed), primaryFallback: added.first ?? marqueeBaseSelection.first)
                }
                lastMarqueeIds = inBox
            }
            .onEnded { _ in cancelMarquee() }
    }

    private func dragURLs(for item: AssetGridItem) -> [URL] { resolvePhotoGridDragURLs(for: item, store: store) }

    private func handleScrollZoomStep(delta: Double) {
        let now = CFAbsoluteTimeGetCurrent()
        guard abs(delta) > 0.1, (now - lastZoomStepAt) >= 0.16 else { return }
        let target = GridDensityPreset.step(from: store.gridItemSize, zoomIn: delta > 0)
        guard abs(target.itemSize - store.gridItemSize) > 0.5 else { return }
        lastZoomStepAt = now
        var instant = Transaction(); instant.disablesAnimations = true
        withTransaction(instant) { store.gridItemSize = target.itemSize }
    }

    private var gridPinchGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                if pinchStartSize == nil { pinchStartSize = store.gridItemSize }
                pinchVisualScale = max(0.86, min(1.16, 1.0 + (value.magnification - 1.0) * 0.42))
            }
            .onEnded { value in
                let start = pinchStartSize ?? store.gridItemSize; pinchStartSize = nil
                let targetPreset = value.magnification >= 1.14
                    ? GridDensityPreset.step(from: start, zoomIn: true)
                    : (value.magnification <= 0.88 ? GridDensityPreset.step(from: start, zoomIn: false) : nil)
                withAnimation(POTagsTheme.motion(POTagsTheme.gridZoomCurve, reduceMotion: reduceMotion)) { pinchVisualScale = 1.0 }
                if let targetPreset, abs(targetPreset.itemSize - store.gridItemSize) > 0.5 {
                    var instant = Transaction(); instant.disablesAnimations = true
                    withTransaction(instant) { store.gridItemSize = targetPreset.itemSize }
                }
            }
    }

    private func handlePrimaryTap(assetId: String) {
        isGridFocused = true
        let flags = NSApp.currentEvent?.modifierFlags ?? []
        let commandPressed = flags.contains(.command), shiftPressed = flags.contains(.shift)
        if commandPressed || shiftPressed || store.selectionState.isMultiSelectMode {
            store.handleGridSelection(assetId: assetId, commandPressed: commandPressed || !shiftPressed, shiftPressed: shiftPressed)
        } else if store.preferences.gridTapBehavior == .selectOnly {
            store.selectionState.focusSingle(assetId)
            if store.showInspector { store.triggerSelectedAssetDetailRefresh() }
        } else { openLightboxWithHeroIfAvailable(assetId: assetId) }
    }
}
