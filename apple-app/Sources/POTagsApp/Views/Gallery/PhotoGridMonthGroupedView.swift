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

        LazyVStack(alignment: .leading, spacing: 24) {
            ForEach(displayedBuckets) { bucket in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(bucket.title)
                            .font(POTagsTheme.fontTitle3)
                            .tracking(-0.3)
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(bucket.items.count)")
                            .font(POTagsTheme.fontFootnote)
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 4)

                    LazyVGrid(columns: columns, spacing: 2) {
                        ForEach(bucket.items) { item in
                            PhotoGridCell(
                                item: item,
                                thumbnailPixelSize: thumbBucket,
                                selectionState: store.selectionState,
                                preferences: store.preferences,
                                isViewingUserAlbum: isViewingUserAlbum,
                                isViewingPerson: currentPersonId != nil,
                                isViewingPrivacyReview: isViewingPrivacyReview,
                                isCompactCell: isCompactCell,
                                isSensitiveProtected: blurEnabled && item.isSensitiveBlurred && !vaultState.isSensitiveRevealed(item.assetId),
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
                            .onAppear {
                                store.prefetchAround(assetId: item.assetId)
                            }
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
        .onChange(of: store.gridRefreshNonce) { _, _ in
            visibleBucketLimit = 8
        }
        .padding(.horizontal, 10)
        .padding(.top, hasTopBanner ? 4 : 76)
        .padding(.bottom, 84)
    }
}
