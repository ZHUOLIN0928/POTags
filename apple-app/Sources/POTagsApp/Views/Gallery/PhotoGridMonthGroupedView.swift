import SwiftUI
import POTagsCore

/// Apple Photos 极简风格按月份分段照片墙（读取 `AppStore` 缓存分桶，零每帧重复 O(N) 计算）
struct PhotoGridMonthGroupedView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(HeroTransitionState.self) private var heroState: HeroTransitionState?
    @Bindable var store: AppStore
    let columns: [GridItem]
    let hasTopBanner: Bool
    let isViewingUserAlbum: Bool
    let isViewingPrivacyReview: Bool
    let isCompactCell: Bool
    let currentPersonId: String?
    let activeSearchMatches: [String: AssetSearchMatch]?
    let dragURLsProvider: (AssetGridItem) -> [URL]
    let onDragInteractionActive: (Bool) -> Void
    let onDragWillBegin: () -> Void
    let onPrimaryTap: (String) -> Void
    let onToggleSelect: (String) -> Void
    var stickyHeaderState: GridStickyHeaderState? = nil
    var anchorTracker: GridScrollAnchorTracker? = nil

    @ViewState private var visibleBucketLimit: Int = 8

    private func contextTargets(for assetId: String) -> [String] {
        store.selectionState.isSelected(assetId)
            ? Array(store.selectionState.selectedAssetIds)
            : [assetId]
    }

    var body: some View {
        let allBuckets = store.cachedMonthBuckets
        let displayedBuckets = allBuckets.prefix(visibleBucketLimit)
        let thumbBucket = store.thumbnailBucketPixelSize
        let blurEnabled = store.preferences.enableSensitiveContentBlur
        let vaultState = store.vaultState
        let bucketSignature = allBuckets.map(\.id)

        LazyVStack(alignment: .leading, spacing: 24) {
            ForEach(displayedBuckets) { bucket in
                VStack(alignment: .leading, spacing: 8) {
                    MonthBucketHeaderRow(
                        bucketId: bucket.id,
                        title: bucket.title,
                        count: bucket.items.count,
                        stickyHeaderState: stickyHeaderState
                    )

                    LazyVGrid(columns: columns, spacing: 2) {
                        ForEach(bucket.items) { item in
                            gridCell(
                                for: item,
                                thumbBucket: thumbBucket,
                                blurEnabled: blurEnabled,
                                vaultState: vaultState
                            )
                        }
                    }
                    .transaction { $0.animation = nil }
                }
                .onAppear {
                    if visibleBucketLimit == displayedBuckets.count,
                       displayedBuckets.count < allBuckets.count,
                       displayedBuckets.suffix(2).contains(where: { $0.id == bucket.id }) {
                        visibleBucketLimit = min(allBuckets.count, visibleBucketLimit + 6)
                    }
                }
            }
        }
        .onAppear {
            expandVisibleBuckets(for: store.selectionState.primarySelectedAssetId)
            stickyHeaderState?.syncBuckets(allBuckets.map { ($0.id, $0.title) })
        }
        .onChange(of: bucketSignature) { _, _ in
            expandVisibleBuckets(for: store.selectionState.primarySelectedAssetId)
            stickyHeaderState?.syncBuckets(allBuckets.map { ($0.id, $0.title) })
        }
        .onChange(of: store.selectionState.primarySelectedAssetId) { _, newId in
            expandVisibleBuckets(for: newId)
        }
        .onChange(of: store.gridRefreshNonce) { _, _ in
            visibleBucketLimit = 8
            expandVisibleBuckets(for: store.selectionState.primarySelectedAssetId)
            stickyHeaderState?.reset()
        }
        .padding(.horizontal, 10)
        .padding(.top, hasTopBanner ? 4 : 92)
        .padding(.bottom, 84)
    }

    private func expandVisibleBuckets(for assetId: String?) {
        guard let assetId else { return }
        let allBuckets = store.cachedMonthBuckets
        guard visibleBucketLimit < allBuckets.count,
              let bucketIdx = allBuckets.firstIndex(where: { bucket in
                  bucket.items.contains(where: { $0.assetId == assetId })
              }),
              bucketIdx >= visibleBucketLimit else { return }
        visibleBucketLimit = min(allBuckets.count, bucketIdx + 3)
    }

    @ViewBuilder
    private func gridCell(
        for item: AssetGridItem,
        thumbBucket: Int,
        blurEnabled: Bool,
        vaultState: VaultState
    ) -> some View {
        PhotoGridCell(
            item: item,
            thumbnailPixelSize: thumbBucket,
            selectionState: store.selectionState,
            preferences: store.preferences,
            isViewingUserAlbum: isViewingUserAlbum,
            isViewingPerson: currentPersonId != nil,
            isViewingPrivacyReview: isViewingPrivacyReview,
            isCompactCell: isCompactCell,
            isSensitiveFlagged: blurEnabled && item.isSensitiveBlurred,
            vaultState: vaultState,
            searchMatch: activeSearchMatches?[item.assetId],
            dragFileURLsProvider: { dragURLsProvider(item) },
            onDragInteractionActive: onDragInteractionActive,
            onDragWillBegin: onDragWillBegin,
            onPrimaryTap: { onPrimaryTap(item.assetId) },
            onToggleSelect: { onToggleSelect(item.assetId) },
            onToggleFavorite: { Task { await store.toggleFavorite(assetId: item.assetId) } },
            onOpenLightbox: {
                if let heroState {
                    heroState.openLightboxWithHero(assetId: item.assetId, store: store, reduceMotion: reduceMotion)
                } else {
                    store.openLightbox(assetId: item.assetId)
                }
            },
            onRevealInFinder: { Task { await store.revealInFinder(assetId: item.assetId) } },
            onExport: {
                if !store.selectionState.isSelected(item.assetId) {
                    store.selectionState.selectSingle(item.assetId)
                }
                store.exportInitialTab = 0
                store.showExportSheet = true
            },
            onRemoveFromAlbum: {
                Task { await store.removeAssetsFromCurrentAlbum(contextTargets(for: item.assetId)) }
            },
            onRemoveFromPerson: currentPersonId.map { pid in
                { Task { await store.unassignAssetFromPerson(assetId: item.assetId, personId: pid) } }
            },
            onMoveToVault: {
                Task { await store.requestMoveAssetsToVault(contextTargets(for: item.assetId)) }
            },
            onMarkPrivacySafe: isViewingPrivacyReview ? {
                Task { await store.markAssetsPrivacySafe(contextTargets(for: item.assetId)) }
            } : nil,
            addToAlbumMenu: {
                AnyView(LazyAddToAlbumMenu(store: store, fallbackAssetId: item.assetId))
            }
        )
        .equatable()
        .id(item.assetId)
        .onAppear {
            anchorTracker?.markAppeared(item.assetId)
            store.prefetchDirectionallyAround(
                assetId: item.assetId,
                isScrollingDown: stickyHeaderState?.currentScrollDirectionIsDown ?? true
            )
        }
        .onDisappear {
            anchorTracker?.markDisappeared(item.assetId)
        }
    }
}

/// Isolated month section header row so only the tiny header row fades and reports
/// viewport position as it hands off into the floating top header bar.
private struct MonthBucketHeaderRow: View {
    let bucketId: String
    let title: String
    let count: Int
    let stickyHeaderState: GridStickyHeaderState?

    @ViewState private var headerOpacity: Double = 1.0

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(POTagsTheme.fontTitle3)
                .tracking(-0.3)
                .monospacedDigit()
                .foregroundStyle(.primary)
            Spacer()
            Text("\(count)")
                .font(POTagsTheme.fontFootnote)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 4)
        .opacity(headerOpacity)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("photoGridViewport")).minY } action: { minY in
            let threshold = GridStickyHeaderState.defaultThreshold
            let band = GridStickyHeaderState.fadeBand
            stickyHeaderState?.updateHeaderMinY(minY, for: bucketId, threshold: threshold)
            let fade: Double
            if minY >= threshold + band {
                fade = 1.0
            } else if minY <= threshold {
                fade = 0.0
            } else {
                fade = Double((minY - threshold) / band)
            }
            if abs(headerOpacity - fade) > 0.02 {
                headerOpacity = fade
            }
        }
        .onDisappear {
            stickyHeaderState?.removeHeaderMinY(for: bucketId, threshold: GridStickyHeaderState.defaultThreshold)
        }
    }
}
