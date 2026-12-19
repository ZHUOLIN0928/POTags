import SwiftUI
import POTagsCore

/// 底部脱机索引折叠抽屉展开后的紧凑条目列表：
/// - 严禁渲染大图网格卡片，避免与上方在线照片墙视觉冲突；
/// - 最多渲染前 30 条并限定滚动高度（280pt），确保上万项脱机索引展开也零卡顿；
/// - 每行包含 34×34 柔和缩略图/媒体角标、文件名与拍摄时间、以及明确的外置卷名徽标。
struct OfflineIndexCompactList: View {
    static let maxVisibleRows = 30

    @Environment(\.colorScheme) private var colorScheme
    let items: [OfflineAssetRowItem]
    let onViewAllOffline: () -> Void

    var body: some View {
        let visibleItems = Array(items.prefix(Self.maxVisibleRows))
        let hasOverflow = items.count > Self.maxVisibleRows

        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                        OfflineIndexCompactRow(item: item)
                        if index < visibleItems.count - 1 {
                            Divider()
                                .overlay(POTagsTheme.hairline(for: colorScheme))
                                .padding(.leading, 56)
                        }
                    }
                }
            }
            .frame(maxHeight: 280)
            .fixedSize(horizontal: false, vertical: true)
            .nativeSoftVerticalEdgeBlur()
            .forceOverlayScrollbars()

            Divider()
                .overlay(POTagsTheme.hairline(for: colorScheme))

            HStack(spacing: 10) {
                Text(
                    hasOverflow
                        ? "仅展示前 \(Self.maxVisibleRows) 项（共 \(items.count) 项脱机），接入对应外置盘后自动恢复联机。"
                        : "原盘当前未连接，接入对应外置盘后自动恢复联机。"
                )
                .font(POTagsTheme.fontMicro)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

                Spacer(minLength: 8)

                Button("查看全部离线", action: onViewAllOffline)
                    .buttonStyle(InlineTextButtonStyle())
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(POTagsTheme.surface(for: colorScheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .frame(maxWidth: 640)
    }
}

private struct OfflineIndexCompactRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let item: OfflineAssetRowItem

    private var subtitleText: String {
        let dateText = POTagsFormatters.displayDate(item.capturedAt)
        if item.mediaKind == .video, let duration = POTagsFormatters.videoDuration(item.durationMs) {
            return "\(dateText) · \(duration)"
        }
        return dateText
    }

    var body: some View {
        HStack(spacing: 10) {
            thumbnailBadge

            VStack(alignment: .leading, spacing: 2) {
                Text(item.primaryFilename)
                    .font(POTagsTheme.fontSubheadlineMedium)
                    .foregroundStyle(.primary.opacity(0.86))
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text(subtitleText)
                    .font(POTagsTheme.fontMicro)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 10)

            volumeBadge
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }

    private var thumbnailBadge: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(POTagsTheme.elevatedSurface(for: colorScheme))

            if let thumbPath = item.thumbnailPath {
                AsyncThumbnailView(
                    filePath: thumbPath,
                    mediaKind: item.thumbnailPath == nil ? item.mediaKind : .photo,
                    isOnline: true,
                    maxPixelSize: 96
                )
                .opacity(0.72)
            } else {
                Image(systemName: item.mediaKind.systemSymbol)
                    .font(POTagsTheme.iconSmall)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme).opacity(0.8))
            }
        }
        .frame(width: 34, height: 34)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 0.75)
        )
    }

    private var volumeBadge: some View {
        HStack(spacing: 4) {
            Image(systemName: "externaldrive.badge.minus")
                .font(POTagsTheme.iconMicro)
            Text(item.volumeName)
                .font(POTagsTheme.fontMicro)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 0.5)
        )
        .help("原文件位于未连接的存储卷「\(item.volumeName)」")
    }
}
