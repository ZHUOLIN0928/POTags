import SwiftUI
import CoreGraphics
import POTagsCore

/// Adaptive rounded QuickLook card: tightly fits photo aspect ratio (zero pillarbox black bars) and zooms continuously from/to its grid cell.
struct QuickLookCardOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let asset: AssetSummary
    let originFrame: CGRect?
    let isExpanded: Bool
    let isInfoRevealed: Bool
    let isPlaybackActive: Bool
    let onDismiss: () -> Void
    let onOpenDetail: (String) -> Void

    @ViewState private var previewImage: CGImage?
    @ViewState private var loadedAssetId: String = ""
    @ViewState private var resolvedVideoPath: String?
    @ViewState private var zoomScale: CGFloat = 1.0
    @ViewState private var pinchScale: CGFloat = 1.0
    @ViewState private var panOffset: CGSize = .zero
    @ViewState private var dragOffset: CGSize = .zero

    private var effectiveZoom: CGFloat { max(1.0, min(6.0, zoomScale * pinchScale)) }
    private var isZoomedIn: Bool { effectiveZoom > 1.01 }
    private var effectivePan: CGSize {
        isZoomedIn ? CGSize(width: panOffset.width + dragOffset.width, height: panOffset.height + dragOffset.height) : .zero
    }

    private var activeDetail: AssetsDetailResult? { store.selectionState.validDetail(for: asset.assetId) }
    private var presentation: AssetDetailPresentation { AssetDetailPresentation(asset: asset, detail: activeDetail) }
    private var isSensitiveProtected: Bool { store.isSensitiveContentProtected(for: asset, detail: activeDetail) }
    private var resolvedFileSizeBytes: Int64 { max(0, presentation.files.reduce(Int64(0)) { $0 + $1.byteSize }) }

    private var cameraLabel: String? {
        let parts = [asset.cameraMake, asset.cameraModel].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if parts.isEmpty { return nil }
        return (parts.count == 2 && parts[1].localizedCaseInsensitiveContains(parts[0])) ? parts[1] : parts.joined(separator: " ")
    }

    private var dimensionsLabel: String? {
        guard let w = asset.width, let h = asset.height, w > 0, h > 0 else { return nil }
        return "\(w) × \(h)"
    }

    private var combinedTags: [String] {
        var result: [String] = []
        for item in presentation.personNames + presentation.sceneTags where !result.contains(item) {
            result.append(item)
            if result.count >= 6 { break }
        }
        return result
    }

    private func resolvedAspectRatio(fastImg: CGImage?) -> CGFloat {
        if let img = (loadedAssetId == asset.assetId ? previewImage : nil) ?? fastImg, img.height > 0 {
            return max(0.48, min(1.95, CGFloat(img.width) / CGFloat(img.height)))
        }
        if let w = asset.width, let h = asset.height, w > 0, h > 0 {
            return max(0.48, min(1.95, CGFloat(w) / CGFloat(h)))
        }
        return 1.33
    }

    var body: some View {
        let fastImg = cachedFastImage()
        GeometryReader { geo in
            let infoWidth: CGFloat = 248
            let maxMediaWidth = max(280, min(geo.size.width * 0.78 - infoWidth, 720))
            let maxCardHeight = max(380, min(geo.size.height * 0.80, 680))
            let aspect = resolvedAspectRatio(fastImg: fastImg)
            let rawMediaWidth = min(maxMediaWidth, maxCardHeight * aspect)
            let rawCardHeight = min(maxCardHeight, max(360, rawMediaWidth / aspect))
            let mediaWidth = floor(max(240, min(maxMediaWidth, rawCardHeight * aspect)))
            let cardHeight = floor(rawCardHeight)
            let fullCardWidth = mediaWidth + infoWidth + 0.5
            let rootFrame = geo.frame(in: .named("potagsWindowRoot"))
            let localOrigin: CGRect? = originFrame.flatMap { rect in
                guard rect.width > 12, rect.height > 12 else { return nil }
                return rect.offsetBy(dx: -rootFrame.origin.x, dy: -rootFrame.origin.y)
            }
            let hasOrigin = localOrigin != nil && !reduceMotion
            let targetOriginX = floor((geo.size.width - fullCardWidth) * 0.5)
            let targetOriginY = floor((geo.size.height - cardHeight) * 0.5)

            let activeMediaWidth = (isExpanded || !hasOrigin) ? mediaWidth : localOrigin!.width
            let activeCardHeight = (isExpanded || !hasOrigin) ? cardHeight : localOrigin!.height
            let activeOriginX = (isExpanded || !hasOrigin) ? targetOriginX : localOrigin!.minX
            let activeOriginY = (isExpanded || !hasOrigin) ? targetOriginY : localOrigin!.minY
            let revealedInfoWidth: CGFloat = (hasOrigin ? isInfoRevealed : true) ? (infoWidth + 0.5) : 0
            let activeCardWidth = activeMediaWidth + revealedInfoWidth
            let activeCornerRadius: CGFloat = (isExpanded || !hasOrigin) ? 20 : 4

            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    mediaPane(width: activeMediaWidth, height: activeCardHeight, fastImg: fastImg)

                    HStack(spacing: 0) {
                        Rectangle()
                            .fill(POTagsTheme.hairline(for: colorScheme))
                            .frame(width: 0.5, height: activeCardHeight)

                        infoStrip(width: infoWidth, height: cardHeight)
                            .offset(x: isInfoRevealed || !hasOrigin ? 0 : -14)
                    }
                    .frame(width: revealedInfoWidth, height: activeCardHeight, alignment: .leading)
                    .clipped()
                    .opacity(isInfoRevealed || !hasOrigin ? 1 : 0)
                }
                .frame(width: activeCardWidth, height: activeCardHeight, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: activeCornerRadius, style: .continuous)
                        .fill(POTagsTheme.surface(for: colorScheme))
                        .opacity(isInfoRevealed || !hasOrigin ? 1 : 0)
                )
                .clipShape(RoundedRectangle(cornerRadius: activeCornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: activeCornerRadius, style: .continuous)
                        .strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 0.8)
                        .opacity(isExpanded ? 1 : 0)
                )
                .shadow(
                    color: Color.black.opacity(isExpanded ? (colorScheme == .dark ? 0.42 : 0.18) : 0.0),
                    radius: isExpanded ? 22 : 0,
                    x: 0,
                    y: isExpanded ? 10 : 0
                )
                .scaleEffect(hasOrigin ? 1.0 : (isExpanded ? 1.0 : 0.92))
                .opacity(hasOrigin ? 1.0 : (isExpanded ? 1.0 : 0.0))
                .offset(x: activeOriginX, y: activeOriginY)
                .contentShape(RoundedRectangle(cornerRadius: activeCornerRadius, style: .continuous))
                .onTapGesture {}
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .ignoresSafeArea()
        .onChange(of: asset.assetId) { _, _ in resetZoom() }
        .onChange(of: isExpanded) { _, expanded in if !expanded { resetZoom() } }
        .task(id: asset.assetId) { await loadPreview() }
    }

    private func mediaPane(width: CGFloat, height: CGFloat, fastImg: CGImage?) -> some View {
        let bounds = CGSize(width: width, height: height)
        let displayedImg = (loadedAssetId == asset.assetId ? previewImage : nil) ?? fastImg
        let canZoom = isExpanded && !isSensitiveProtected
        return ZStack {
            Color(hex: 0x0F0F11)

            Group {
                if asset.mediaKind == .video, let videoPath = resolvedVideoPath ?? store.fastPreviewPath(for: asset.assetId), asset.isOnline {
                    QuickLookInlineVideoPlayer(filePath: videoPath, isSensitiveProtected: isSensitiveProtected, isPlaybackActive: isPlaybackActive)
                        .frame(width: width, height: height)
                } else if let img = displayedImg {
                    Image(decorative: img, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                        .blur(radius: isSensitiveProtected ? 28 : 0)
                        .frame(width: width, height: height)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: asset.isOnline ? asset.mediaKind.systemSymbol : "externaldrive.badge.minus")
                            .font(POTagsTheme.iconEmpty).foregroundStyle(Color.white.opacity(0.45))
                        Text(asset.isOnline ? "正在加载预览..." : "存储卷离线")
                            .font(POTagsTheme.fontFootnote).foregroundStyle(Color.white.opacity(0.55))
                    }
                }
            }
            .scaleEffect(effectiveZoom)
            .offset(effectivePan)

            if isSensitiveProtected {
                VStack(spacing: 6) {
                    Image(systemName: "eye.slash.fill").font(POTagsTheme.iconLarge)
                    Text("已开启敏感内容模糊保护").font(POTagsTheme.fontFootnoteMedium)
                }
                .foregroundStyle(Color.white.opacity(0.92))
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Capsule(style: .continuous).fill(Color.black.opacity(0.52)))
            } else if asset.mediaKind == .livePhoto {
                VStack {
                    HStack {
                        HStack(spacing: 4) {
                            Image(systemName: "livephoto").font(POTagsTheme.iconMicro)
                            Text("实况").font(POTagsTheme.fontMicro)
                        }
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule(style: .continuous).fill(Color.black.opacity(0.52)))
                        Spacer()
                    }
                    Spacer()
                }
                .padding(14).allowsHitTesting(false)
            }

            if canZoom && effectiveZoom > 1.02 {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) { resetZoom() }
                        } label: {
                            Text(String(format: "%.1f×", effectiveZoom))
                                .font(POTagsTheme.fontMicro).monospacedDigit()
                                .padding(.horizontal, 10)
                        }
                        .buttonStyle(FloatingGlassControlButtonStyle(isCircle: false, size: 28))
                        .help("还原缩放 (1.0×)")
                    }
                }
                .padding(12)
            }
        }
        .frame(width: width, height: height)
        .clipped()
        .contentShape(Rectangle())
        .gesture(canZoom ? MagnifyGesture()
            .onChanged { pinchScale = $0.magnification }
            .onEnded { value in
                let finalZoom = max(1.0, min(6.0, zoomScale * value.magnification))
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    zoomScale = finalZoom < 1.06 ? 1.0 : finalZoom
                    panOffset = finalZoom < 1.06 ? .zero : clampedPan(panOffset, zoom: finalZoom, bounds: bounds)
                    pinchScale = 1.0; dragOffset = .zero
                }
            } : nil)
        .simultaneousGesture(canZoom && isZoomedIn ? DragGesture(minimumDistance: 2)
            .onChanged { dragOffset = $0.translation }
            .onEnded { value in
                let next = clampedPan(CGSize(width: panOffset.width + value.translation.width, height: panOffset.height + value.translation.height), zoom: effectiveZoom, bounds: bounds)
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) { panOffset = next; dragOffset = .zero }
            } : nil)
        .onTapGesture(count: 2) {
            guard canZoom else { return }
            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                if isZoomedIn { resetZoom() } else { zoomScale = 2.2; pinchScale = 1.0; panOffset = .zero; dragOffset = .zero }
            }
        }
    }

    private func resetZoom() {
        zoomScale = 1.0; pinchScale = 1.0; panOffset = .zero; dragOffset = .zero
    }

    private func clampedPan(_ proposed: CGSize, zoom: CGFloat, bounds: CGSize) -> CGSize {
        let maxX = max(0, (zoom - 1.0) * bounds.width * 0.5)
        let maxY = max(0, (zoom - 1.0) * bounds.height * 0.5)
        return CGSize(width: max(-maxX, min(maxX, proposed.width)), height: max(-maxY, min(maxY, proposed.height)))
    }

    private func infoStrip(width: CGFloat, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Image(systemName: asset.mediaKind.systemSymbol).font(POTagsTheme.iconSmall).foregroundStyle(.secondary)
                        Text(mediaTypeLabel).font(POTagsTheme.fontMicro).foregroundStyle(.secondary)
                    }
                    Text(asset.primaryFilename)
                        .font(POTagsTheme.fontBodyStrong).foregroundStyle(.primary)
                        .lineLimit(2).truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Button(action: onDismiss) {
                    Image(systemName: "xmark").font(POTagsTheme.iconSmall).foregroundStyle(.secondary)
                }
                .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
                .help("关闭速览 (Esc / Space)")
            }
            .padding(.bottom, 14)

            Divider().opacity(0.5).padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    metaRow(symbol: "calendar", label: "拍摄时间", value: POTagsFormatters.displayDate(asset.capturedAt))
                    if let dims = dimensionsLabel {
                        let sizeStr = resolvedFileSizeBytes > 0 ? " · \(POTagsFormatters.fileSize(resolvedFileSizeBytes))" : ""
                        metaRow(symbol: "aspectratio", label: "尺寸与大小", value: "\(dims)\(sizeStr)")
                    } else if resolvedFileSizeBytes > 0 {
                        metaRow(symbol: "doc", label: "文件大小", value: POTagsFormatters.fileSize(resolvedFileSizeBytes))
                    }
                    if let dur = POTagsFormatters.videoDuration(asset.durationMs), asset.mediaKind == .video {
                        metaRow(symbol: "clock", label: "时长", value: dur)
                    }
                    if let camera = cameraLabel { metaRow(symbol: "camera", label: "设备", value: camera) }
                    if let location = asset.locationLabel, !location.isEmpty { metaRow(symbol: "mappin.and.ellipse", label: "地点", value: location) }
                    if asset.rating > 0 {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("评分").font(POTagsTheme.fontMicro).foregroundStyle(.tertiary)
                            HStack(spacing: 3) {
                                ForEach(1...5, id: \.self) { star in
                                    Image(systemName: star <= asset.rating ? "star.fill" : "star")
                                        .font(POTagsTheme.iconSmall)
                                        .foregroundStyle(star <= asset.rating ? Color.accentColor : Color.secondary.opacity(0.35))
                                }
                            }
                        }
                    }
                    if !combinedTags.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("标签").font(POTagsTheme.fontMicro).foregroundStyle(.tertiary)
                            FlowLayout(spacing: 5) {
                                ForEach(combinedTags, id: \.self) { tag in
                                    Text(tag)
                                        .font(POTagsTheme.fontMicro).foregroundStyle(.secondary)
                                        .padding(.horizontal, 8).padding(.vertical, 3)
                                        .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.never)

            Spacer(minLength: 12)

            VStack(spacing: 8) {
                Button { onOpenDetail(asset.assetId) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right").font(POTagsTheme.iconSmall)
                        Text("打开详情")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryActionButtonStyle())

                HStack(spacing: 8) {
                    Button { Task { await store.toggleFavorite(assetId: asset.assetId) } } label: {
                        HStack(spacing: 5) {
                            Image(systemName: asset.isFavorite ? "heart.fill" : "heart")
                                .font(POTagsTheme.iconSmall)
                                .foregroundStyle(asset.isFavorite ? Color.red : Color.primary)
                                .symbolEffect(.bounce, value: asset.isFavorite)
                            Text(asset.isFavorite ? "已收藏" : "收藏")
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())

                    Button { Task { await store.revealInFinder(assetId: asset.assetId) } } label: {
                        Image(systemName: "folder").font(POTagsTheme.iconRegular)
                    }
                    .buttonStyle(GhostIconButtonStyle(size: 38, filledBackground: true))
                    .help("在访达中显示")
                }
            }
        }
        .padding(18)
        .frame(width: width, height: height)
    }

    private var mediaTypeLabel: String {
        switch asset.mediaKind {
        case .photo: return "照片"
        case .video: return "视频"
        case .livePhoto: return "实况照片"
        }
    }

    private func metaRow(symbol: String, label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: symbol).font(POTagsTheme.iconMicro).foregroundStyle(.tertiary)
                Text(label).font(POTagsTheme.fontMicro).foregroundStyle(.tertiary)
            }
            Text(value).font(POTagsTheme.fontFootnote).monospacedDigit().foregroundStyle(.primary).lineLimit(2)
        }
    }

    private func cachedFastImage() -> CGImage? {
        guard let path = store.fastPreviewPath(for: asset.assetId) else { return nil }
        return ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: 1600, fallbackPixelSize: 512)
            ?? ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: 512, fallbackPixelSize: 360)
    }

    private func loadPreview() async {
        let targetId = asset.assetId
        loadedAssetId = targetId
        resolvedVideoPath = asset.mediaKind == .video ? store.fastPreviewPath(for: targetId) : nil
        previewImage = cachedFastImage()
        let path = await store.resolveLocalFilePath(for: targetId)
        guard !Task.isCancelled, asset.assetId == targetId else { return }
        if let path {
            if asset.mediaKind == .video { resolvedVideoPath = path }
            else if let hi = await ThumbnailCache.shared.thumbnail(for: path, mediaKind: asset.mediaKind, maxPixelSize: 1600, priority: .visible),
                    !Task.isCancelled, asset.assetId == targetId {
                previewImage = hi
            }
        }
        if store.selectionState.validDetail(for: targetId) == nil { store.triggerSelectedAssetDetailRefresh() }
    }
}
