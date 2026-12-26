import SwiftUI
import POTagsCore

/// 单个策展故事的杂志式详情页：头部摘要 + 一键进入极速选片 + 资产网格直达大图。
struct StoryboardDetailView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore
    let story: StoryboardStory
    let leadingSafeInset: CGFloat
    let onBack: () -> Void

    private let columns = [GridItem(.adaptive(minimum: 168, maximum: 260), spacing: 10)]

    var body: some View {
        let storyAssets = store.storyboardAssets(for: story)
        ZStack(alignment: .top) {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    heroHeader

                    if storyAssets.isEmpty {
                        POTagsEmptyStateView(
                            symbol: "photo.on.rectangle.angled",
                            title: "此故事暂无在线媒体"
                        )
                        .frame(minHeight: 240)
                    } else {
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(storyAssets) { asset in
                                StoryboardAssetTile(
                                    asset: asset,
                                    filePath: store.fastPreviewPath(for: asset.assetId),
                                    onOpen: { store.openStoryAssetInLightbox(assetId: asset.assetId) }
                                )
                            }
                        }
                    }
                }
                .padding(.top, 84)
                .padding(.horizontal, 28)
                .padding(.bottom, 36)
            }
            .nativeSoftVerticalEdgeBlur()
            .forceOverlayScrollbars(topInset: 68)

            ProgressiveTopEdgeBlur(height: 82)

            HStack(spacing: 12) {
                Button(action: onBack) {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left")
                            .font(POTagsTheme.iconSmall)
                        Text("故事板")
                            .font(POTagsTheme.fontSubheadlineMedium)
                    }
                    .padding(.horizontal, 12)
                }
                .buttonStyle(FloatingGlassControlButtonStyle(size: 36))
                .keyboardShortcut("[", modifiers: .command)

                Spacer()

                Button {
                    store.triageStory(story)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.stack.3d.up")
                            .font(POTagsTheme.iconSmall)
                        Text("极速选片")
                            .font(POTagsTheme.fontSubheadlineMedium)
                    }
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .disabled(storyAssets.isEmpty)
            }
            .padding(.leading, 20 + leadingSafeInset)
            .padding(.trailing, 20)
            .padding(.top, 14)
        }
    }

    private var heroHeader: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(story.title)
                .font(POTagsTheme.fontDisplay)
                .tracking(-0.6)
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))

            HStack(spacing: 12) {
                Text(story.dateLabel)
                    .font(POTagsTheme.fontBodyMedium)
                    .monospacedDigit()
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))

                Text("·")
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))

                Text(AppStore.formatMediaSubtitle(photos: story.photoCount, videos: story.videoCount))
                    .font(POTagsTheme.fontBodyMedium)
                    .monospacedDigit()
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))

                if !story.peopleNames.isEmpty {
                    Text("·")
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    Label(story.peopleNames.joined(separator: "、"), systemImage: "person.2")
                        .font(POTagsTheme.fontBody)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        .lineLimit(1)
                }
            }

            if let ocr = story.ocrExcerpt {
                Text("“\(ocr)”")
                    .font(POTagsTheme.fontBody)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    .lineLimit(2)
            }
        }
    }
}

private struct StoryboardAssetTile: View {
    @Environment(\.colorScheme) private var colorScheme
    let asset: AssetSummary
    let filePath: String?
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            ZStack(alignment: .bottomLeading) {
                AsyncThumbnailView(
                    filePath: filePath,
                    mediaKind: asset.mediaKind,
                    isOnline: asset.isOnline,
                    maxPixelSize: 512,
                    fallbackPixelSize: 360
                )
                .aspectRatio(4.0 / 3.0, contentMode: .fill)
                .clipped()

                if asset.isFavorite || asset.rating > 0 || asset.mediaKind == .video {
                    HStack(spacing: 6) {
                        if asset.isFavorite {
                            Image(systemName: "heart.fill")
                                .font(POTagsTheme.iconMicro)
                        }
                        if asset.rating > 0 {
                            Text("\(asset.rating)★")
                                .font(POTagsTheme.fontMicro)
                                .monospacedDigit()
                        }
                        Spacer()
                        if asset.mediaKind == .video, let duration = POTagsFormatters.videoDuration(asset.durationMs) {
                            Text(duration)
                                .font(POTagsTheme.fontMicro)
                                .monospacedDigit()
                        }
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        LinearGradient(
                            colors: [.clear, Color.black.opacity(0.48)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 1)
            )
        }
        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10, fillWhenIdle: false))
    }
}
