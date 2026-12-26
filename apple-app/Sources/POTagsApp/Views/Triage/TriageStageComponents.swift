import SwiftUI
import POTagsCore

/// 极速选片主图解码与完成汇总子组件，保持 `FastTriageView` 单一职责与 ≤250 行粒度。
struct TriageImageStage: View {
    @Environment(\.colorScheme) private var colorScheme
    let asset: AssetSummary
    let filePath: String?
    let maxPixelSize: Int

    private struct LoadedFrame {
        let assetId: String
        let image: CGImage?
    }

    @ViewState private var frame: LoadedFrame?

    private var displayedImage: CGImage? {
        if let frame, frame.assetId == asset.assetId, let img = frame.image {
            return img
        }
        guard let filePath else { return nil }
        return ThumbnailCache.shared.cachedMemoryImage(for: filePath, maxPixelSize: maxPixelSize, fallbackPixelSize: 512)
            ?? ThumbnailCache.shared.cachedMemoryImage(for: filePath, maxPixelSize: 360)
    }

    var body: some View {
        ZStack {
            if let img = displayedImage {
                Image(decorative: img, scale: 1.0)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if asset.mediaKind == .video, let duration = POTagsFormatters.videoDuration(asset.durationMs) {
                    VStack {
                        Spacer()
                        HStack(spacing: 6) {
                            Image(systemName: "play.fill")
                                .font(POTagsTheme.iconMicro)
                            Text(duration)
                                .font(POTagsTheme.fontCaptionSemibold)
                                .monospacedDigit()
                        }
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule(style: .continuous).fill(Color.black.opacity(0.60)))
                        .padding(.bottom, 16)
                    }
                    .allowsHitTesting(false)
                }
            } else {
                POTagsEmptyStateView(
                    symbol: asset.isOnline ? asset.mediaKind.systemSymbol : "externaldrive.badge.minus",
                    title: asset.primaryFilename,
                    subtitle: asset.isOnline ? nil : "原片离线"
                )
            }
        }
        .task(id: "\(asset.assetId)#\(filePath ?? "")#\(maxPixelSize)") {
            guard asset.isOnline, let filePath else {
                frame = LoadedFrame(assetId: asset.assetId, image: nil)
                return
            }
            let targetPixels = asset.mediaKind == .video ? 960 : maxPixelSize
            let loaded = await ThumbnailCache.shared.thumbnail(
                for: filePath,
                mediaKind: asset.mediaKind,
                maxPixelSize: targetPixels,
                priority: .visible
            )
            guard !Task.isCancelled else { return }
            frame = LoadedFrame(assetId: asset.assetId, image: loaded)
        }
    }
}

struct TriageCompletionView: View {
    @Environment(\.colorScheme) private var colorScheme
    let keptCount: Int
    let rejectedCount: Int
    let totalCount: Int
    let usesRPCTrash: Bool
    let canUndo: Bool
    let onUndo: () -> Void
    let onReviewAgain: () -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "checkmark.circle")
                .font(POTagsTheme.iconHero)
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))

            Text("本轮选片已完成")
                .font(POTagsTheme.fontTitle2)
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))

            HStack(spacing: 24) {
                summaryMetric(label: "保留", value: keptCount)
                summaryMetric(label: usesRPCTrash ? "移入废片" : "标记淘汰", value: rejectedCount)
                summaryMetric(label: "总计", value: totalCount)
            }

            HStack(spacing: 12) {
                if canUndo {
                    Button("撤销最后一步", action: onUndo)
                        .buttonStyle(QuietSecondaryButtonStyle())
                }
                Button("重新浏览", action: onReviewAgain)
                    .buttonStyle(QuietSecondaryButtonStyle())

                Button("返回图库", action: onDone)
                    .buttonStyle(PrimaryActionButtonStyle())
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func summaryMetric(label: String, value: Int) -> some View {
        VStack(spacing: 4) {
            Text("\(value)")
                .font(POTagsTheme.fontTitle1)
                .monospacedDigit()
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
            Text(label)
                .font(POTagsTheme.fontCaption)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
        }
    }
}
