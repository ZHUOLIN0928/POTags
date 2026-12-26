import SwiftUI
import POTagsCore

/// 杂志策展主封面卡（1 张主视觉封面 + 最多 3 张右侧拼贴 + 简洁排印元信息）。
struct StoryboardFeaturedCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let store: AppStore
    let story: StoryboardStory
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            GeometryReader { geo in
                let isWide = geo.size.width >= 760
                let coverWidth = isWide ? geo.size.width * 0.62 : geo.size.width
                HStack(spacing: 0) {
                    mediaSpread(width: coverWidth, height: geo.size.height)
                    if isWide {
                        editorialMeta(isHero: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                            .padding(28)
                    }
                }
            }
            .frame(height: 332)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 1)
            )
        }
        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 20, fillWhenIdle: true))
    }

    private func mediaSpread(width: CGFloat, height: CGFloat) -> some View {
        let sideIds = Array(story.collageAssetIds.prefix(3))
        let hasSide = !sideIds.isEmpty
        return HStack(spacing: 2) {
            thumbnailTile(assetId: story.coverAssetId, maxPixelSize: 1024)
                .frame(width: hasSide ? width * 0.68 : width, height: height)
                .clipped()

            if hasSide {
                VStack(spacing: 2) {
                    ForEach(sideIds, id: \.self) { id in
                        thumbnailTile(assetId: id, maxPixelSize: 512)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                    }
                }
                .frame(width: max(0, width * 0.32 - 2), height: height)
            }
        }
    }

    private func editorialMeta(isHero: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("精选故事")
                .font(POTagsTheme.fontMicro)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule(style: .continuous)
                        .fill(POTagsTheme.elevatedSurface(for: colorScheme))
                )

            Text(story.title)
                .font(isHero ? POTagsTheme.fontDisplay : POTagsTheme.fontTitle3)
                .tracking(-0.5)
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                .lineLimit(2)

            Text(story.dateLabel)
                .font(POTagsTheme.fontSubheadlineMedium)
                .monospacedDigit()
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))

            if !story.peopleNames.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "person.2")
                        .font(POTagsTheme.iconMicro)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    Text(story.peopleNames.joined(separator: " · "))
                        .font(POTagsTheme.fontCaption)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        .lineLimit(1)
                }
            }

            if let ocr = story.ocrExcerpt {
                Text("“\(ocr)”")
                    .font(POTagsTheme.fontFootnote)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    .lineLimit(2)
                    .padding(.top, 2)
            }

            Spacer(minLength: 8)

            HStack(spacing: 12) {
                Text(countSummary(for: story))
                    .font(POTagsTheme.fontCaptionSemibold)
                    .monospacedDigit()
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                if story.favoriteCount > 0 {
                    Label("\(story.favoriteCount)", systemImage: "heart.fill")
                        .font(POTagsTheme.fontCaption)
                        .monospacedDigit()
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                }
                Spacer()
                Image(systemName: "arrow.right")
                    .font(POTagsTheme.iconSmall)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }
        }
    }

    private func thumbnailTile(assetId: String, maxPixelSize: Int) -> some View {
        let asset = store.storyboardAssetSummary(id: assetId)
        return AsyncThumbnailView(
            filePath: store.fastPreviewPath(for: assetId),
            mediaKind: asset?.mediaKind ?? .photo,
            isOnline: asset?.isOnline ?? true,
            maxPixelSize: maxPixelSize,
            fallbackPixelSize: 360
        )
    }

    private func countSummary(for story: StoryboardStory) -> String {
        AppStore.formatMediaSubtitle(photos: story.photoCount, videos: story.videoCount)
    }
}

/// 杂志策展次级故事卡（主封面 + 最多 2 张副图拼贴 + 日期/地点/人物/张数）。
struct StoryboardStoryCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let store: AppStore
    let story: StoryboardStory
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 0) {
                collageHeader
                    .frame(height: 196)
                    .clipped()

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(story.title)
                            .font(POTagsTheme.fontTitle3)
                            .tracking(-0.2)
                            .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text("\(story.totalCount) 项")
                            .font(POTagsTheme.fontCaptionSemibold)
                            .monospacedDigit()
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    }

                    Text(story.dateLabel)
                        .font(POTagsTheme.fontCaption)
                        .monospacedDigit()
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        .lineLimit(1)

                    if !story.peopleNames.isEmpty || story.ocrExcerpt != nil {
                        HStack(spacing: 8) {
                            if !story.peopleNames.isEmpty {
                                Label(story.peopleNames.prefix(2).joined(separator: " · "), systemImage: "person.2")
                                    .font(POTagsTheme.fontMicro)
                                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                                    .lineLimit(1)
                            }
                            if let ocr = story.ocrExcerpt, story.peopleNames.isEmpty {
                                Text("“\(ocr)”")
                                    .font(POTagsTheme.fontMicro)
                                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 1)
            )
        }
        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 16, fillWhenIdle: true))
    }

    private var collageHeader: some View {
        let subIds = Array(story.collageAssetIds.prefix(2))
        return GeometryReader { geo in
            if subIds.count == 2 {
                HStack(spacing: 2) {
                    tile(assetId: story.coverAssetId, maxPixelSize: 640)
                        .frame(width: geo.size.width * 0.62, height: geo.size.height)
                        .clipped()
                    VStack(spacing: 2) {
                        tile(assetId: subIds[0], maxPixelSize: 360)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                        tile(assetId: subIds[1], maxPixelSize: 360)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                    }
                    .frame(width: max(0, geo.size.width * 0.38 - 2), height: geo.size.height)
                }
            } else if subIds.count == 1 {
                HStack(spacing: 2) {
                    tile(assetId: story.coverAssetId, maxPixelSize: 640)
                        .frame(width: geo.size.width * 0.58, height: geo.size.height)
                        .clipped()
                    tile(assetId: subIds[0], maxPixelSize: 512)
                        .frame(width: max(0, geo.size.width * 0.42 - 2), height: geo.size.height)
                        .clipped()
                }
            } else {
                tile(assetId: story.coverAssetId, maxPixelSize: 640)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
            }
        }
    }

    private func tile(assetId: String, maxPixelSize: Int) -> some View {
        let asset = store.storyboardAssetSummary(id: assetId)
        return AsyncThumbnailView(
            filePath: store.fastPreviewPath(for: assetId),
            mediaKind: asset?.mediaKind ?? .photo,
            isOnline: asset?.isOnline ?? true,
            maxPixelSize: maxPixelSize,
            fallbackPixelSize: 360
        )
    }
}
