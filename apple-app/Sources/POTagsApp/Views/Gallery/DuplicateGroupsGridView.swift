import SwiftUI
import POTagsCore

/// Apple Photos 极简风格重复照片分组视图：
/// - 零嵌套卡片框、零顶部提示条、零冗余胶囊，直接在纯画布上以极细分割线与充裕留白分隔每组；
/// - 仅在最佳保留项下方标出克制单色勾选标记与像素/体积，支持分组分页加载保持 120Hz 原生交互。
struct DuplicateGroupsGridView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(HeroTransitionState.self) private var heroState: HeroTransitionState?
    @Bindable var store: AppStore
    let columns: [GridItem]
    var stickyHeaderState: GridStickyHeaderState? = nil
    let dragURLsProvider: (AssetGridItem) -> [URL]
    let onPrimaryTap: (String) -> Void
    let onToggleSelect: (String) -> Void
    let onDragInteractionActive: (Bool) -> Void
    let onDragWillBegin: () -> Void

    @ViewState private var visibleBucketLimit: Int = 16

    private var groups: [DuplicateGroupBucket] {
        store.cachedDuplicateBuckets
    }

    var body: some View {
        let buckets = groups
        let displayedBuckets = buckets.prefix(visibleBucketLimit)
        let allRedundantIds = buckets.flatMap(\.nonRecommendedIds)
        let thumbBucket = store.thumbnailBucketPixelSize

        LazyVStack(alignment: .leading, spacing: 0) {
            if buckets.count > 1 && !allRedundantIds.isEmpty {
                HStack {
                    Text("\(buckets.count) 组相似照片")
                        .font(POTagsTheme.fontFootnote)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("选择全部待复核项") {
                        store.selectNonRecommendedDuplicates(ids: allRedundantIds, replaceExisting: true)
                    }
                    .buttonStyle(InlineTextButtonStyle(prominent: true))
                }
                .padding(.bottom, 16)
            }

            ForEach(Array(displayedBuckets.enumerated()), id: \.element.id) { index, bucket in
                if index > 0 {
                    Rectangle()
                        .fill(POTagsTheme.hairline(for: colorScheme))
                        .frame(height: 0.5)
                        .padding(.vertical, 22)
                }
                duplicateGroupSection(bucket: bucket, thumbBucket: thumbBucket)
                    .onAppear {
                        if visibleBucketLimit == displayedBuckets.count,
                           displayedBuckets.count < buckets.count,
                           displayedBuckets.suffix(3).contains(where: { $0.id == bucket.id }) {
                            visibleBucketLimit = min(buckets.count, visibleBucketLimit + 12)
                        }
                    }
            }
        }
        .onAppear { expandVisibleBuckets(for: store.selectionState.primarySelectedAssetId) }
        .onChange(of: store.selectionState.primarySelectedAssetId) { _, newId in expandVisibleBuckets(for: newId) }
        .onChange(of: store.gridRefreshNonce) { _, _ in
            visibleBucketLimit = 16
            expandVisibleBuckets(for: store.selectionState.primarySelectedAssetId)
        }
        .padding(.horizontal, 16)
        .padding(.top, 84)
        .padding(.bottom, 76)
    }

    private func expandVisibleBuckets(for assetId: String?) {
        guard let assetId else { return }
        let buckets = groups
        guard visibleBucketLimit < buckets.count,
              let bucketIdx = buckets.firstIndex(where: { bucket in
                  bucket.members.contains(where: { $0.id == assetId })
              }),
              bucketIdx >= visibleBucketLimit else { return }
        visibleBucketLimit = min(buckets.count, bucketIdx + 4)
    }

    private func duplicateGroupSection(bucket: DuplicateGroupBucket, thumbBucket: Int) -> some View {
        let redundant = bucket.nonRecommendedIds
        let headerTitle: String = {
            if let sim = bucket.similarityDisplay {
                return "\(bucket.members.count) 张\(bucket.kindLabel) · \(sim)"
            }
            return "\(bucket.members.count) 张\(bucket.kindLabel)"
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(headerTitle)
                    .font(POTagsTheme.fontSubheadlineMedium)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                if !redundant.isEmpty {
                    Button("选择待复核项") {
                        store.selectNonRecommendedDuplicates(ids: redundant, replaceExisting: false)
                    }
                    .buttonStyle(InlineTextButtonStyle(prominent: true))
                }
            }

            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(bucket.members) { member in
                    VStack(alignment: .leading, spacing: 5) {
                        PhotoGridCell(
                            item: member.gridItem,
                            thumbnailPixelSize: thumbBucket,
                            selectionState: store.selectionState,
                            preferences: store.preferences,
                            isViewingUserAlbum: false,
                            isViewingPerson: false,
                            isViewingPrivacyReview: false,
                            isCompactCell: store.gridItemSize < 110,
                            isSensitiveFlagged: store.preferences.enableSensitiveContentBlur && member.gridItem.isSensitiveBlurred,
                            vaultState: store.vaultState,
                            searchMatch: nil,
                            dragFileURLsProvider: { dragURLsProvider(member.gridItem) },
                            onDragInteractionActive: onDragInteractionActive,
                            onDragWillBegin: onDragWillBegin,
                            onPrimaryTap: { onPrimaryTap(member.id) },
                            onToggleSelect: { onToggleSelect(member.id) },
                            onToggleFavorite: { Task { await store.toggleFavorite(assetId: member.id) } },
                            onOpenLightbox: {
                                if let heroState {
                                    heroState.openLightboxWithHero(assetId: member.id, store: store, reduceMotion: reduceMotion)
                                } else {
                                    store.openLightbox(assetId: member.id)
                                }
                            },
                            onRevealInFinder: { Task { await store.revealInFinder(assetId: member.id) } },
                            onExport: {
                                if !store.selectionState.isSelected(member.id) {
                                    store.selectionState.selectSingle(member.id)
                                }
                                store.exportInitialTab = 0
                                store.showExportSheet = true
                            },
                            onRemoveFromAlbum: {},
                            onRemoveFromPerson: nil,
                            onMoveToVault: {
                                let targets = store.selectionState.isSelected(member.id)
                                    ? Array(store.selectionState.selectedAssetIds)
                                    : [member.id]
                                Task { await store.requestMoveAssetsToVault(targets) }
                            },
                            onMarkPrivacySafe: nil,
                            addToAlbumMenu: {
                                AnyView(LazyAddToAlbumMenu(store: store, fallbackAssetId: member.id))
                            }
                        )
                        .equatable()
                        .id(member.id)
                        .onAppear {
                            store.prefetchDirectionallyAround(
                                assetId: member.id,
                                isScrollingDown: stickyHeaderState?.currentScrollDirectionIsDown ?? true
                            )
                        }

                        memberFooter(member)
                    }
                }
            }
            .transaction { $0.animation = nil }
        }
    }

    private func memberFooter(_ member: DuplicateGroupMember) -> some View {
        let dims = member.asset.displayDimensions
        let size = POTagsFormatters.fileSize(member.asset.totalByteSize)
        let meta = dims.map { "\($0) · \(size)" } ?? size

        return HStack(spacing: 4) {
            if member.recommendedKeep {
                Image(systemName: "checkmark.circle.fill")
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(.primary)
                Text("推荐")
                    .help(member.keepReasonDisplay ?? "建议保留，请对比细节")
                    .font(POTagsTheme.fontMicro)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Text("· \(meta)")
                    .font(POTagsTheme.fontMicro)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } else {
                Text(meta)
                    .font(POTagsTheme.fontMicro)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 16, maxHeight: 16, alignment: .leading)
        .padding(.horizontal, 2)
    }
}
