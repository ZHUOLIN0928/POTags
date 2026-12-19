import SwiftUI
import CoreGraphics
import POTagsCore

/// Isolated QuickLook + Spacebar monitor host so MainWorkspaceView.body never reads heroState.quickLookAssetId.
struct QuickLookOverlayHost: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let store: AppStore
    let heroState: HeroTransitionState
    let isGalleryActive: Bool

    var body: some View {
        let isWorkspaceActive = store.launchPhase == .workspace && !store.isLightboxOpen
        let qlAsset = heroState.quickLookAssetId.flatMap { store.assetIndexById[$0].map { store.assets[$0] } }
        let dismiss = {
            withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                heroState.closeQuickLook()
            }
        }
        ZStack {
            if isWorkspaceActive, let qlAsset {
                Color.black.opacity(colorScheme == .dark ? 0.44 : 0.30)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: dismiss)
                    .transition(.opacity)
                    .zIndex(0)

                QuickLookCardOverlay(
                    store: store,
                    asset: qlAsset,
                    onDismiss: dismiss,
                    onOpenDetail: { heroState.openLightboxWithHero(assetId: $0, store: store, reduceMotion: reduceMotion) }
                )
                .transition(reduceMotion ? .opacity : .scale(scale: 0.92).combined(with: .opacity))
                .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(isWorkspaceActive && qlAsset != nil)
        .background(
            SpacebarQuickLookMonitor(
                isActive: isWorkspaceActive && isGalleryActive,
                activeQuickLookAssetId: qlAsset?.assetId,
                targetAssetIdProvider: { heroState.hoveredAssetId ?? store.selectionState.primarySelectedAssetId },
                onOpen: { assetId in
                    withAnimation(POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion)) { heroState.openQuickLook(assetId: assetId, store: store) }
                    store.selectionState.focusSingle(assetId)
                },
                onClose: dismiss,
                onStepSelection: { delta in
                    store.moveSelection(delta: delta)
                    if let nextId = store.selectionState.primarySelectedAssetId { heroState.openQuickLook(assetId: nextId, store: store) }
                }
            )
            .allowsHitTesting(false)
        )
    }
}

/// Centered floating rounded QuickLook preview card (never fullscreen).
/// Left ~72% displays high-res photo/video poster; right ~28% shows a clean minimalist metadata strip.
struct QuickLookCardOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let asset: AssetSummary
    let onDismiss: () -> Void
    let onOpenDetail: (String) -> Void

    @ViewState private var previewImage: CGImage?
    @ViewState private var loadedAssetId: String = ""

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

    var body: some View {
        GeometryReader { geo in
            let cardWidth = min(max(560, geo.size.width * 0.72), 920)
            let cardHeight = min(max(400, geo.size.height * 0.76), 640)
            let mediaWidth = floor(cardWidth * 0.72)

            ZStack {
                HStack(spacing: 0) {
                    mediaPane(width: mediaWidth, height: cardHeight)

                    Rectangle()
                        .fill(POTagsTheme.hairline(for: colorScheme))
                        .frame(width: 0.5, height: cardHeight)

                    infoStrip(width: cardWidth - mediaWidth - 0.5, height: cardHeight)
                }
                .frame(width: cardWidth, height: cardHeight)
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(POTagsTheme.surface(for: colorScheme)))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 0.8))
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.18), radius: 20, x: 0, y: 10)
                .compositingGroup()
                .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .onTapGesture {}
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: asset.assetId) {
            await loadPreview()
        }
    }

    private func mediaPane(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            Color(hex: 0x0F0F11)

            if let img = (loadedAssetId == asset.assetId ? previewImage : nil) ?? cachedFastImage() {
                Image(decorative: img, scale: 1.0)
                    .resizable()
                    .scaledToFit()
                    .padding(14)
                    .blur(radius: isSensitiveProtected ? 28 : 0)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: asset.isOnline ? asset.mediaKind.systemSymbol : "externaldrive.badge.minus")
                        .font(POTagsTheme.iconEmpty)
                        .foregroundStyle(Color.white.opacity(0.45))
                    Text(asset.isOnline ? "正在加载预览..." : "存储卷离线")
                        .font(POTagsTheme.fontFootnote)
                        .foregroundStyle(Color.white.opacity(0.55))
                }
            }

            if isSensitiveProtected {
                VStack(spacing: 6) {
                    Image(systemName: "eye.slash.fill")
                        .font(POTagsTheme.iconLarge)
                    Text("已开启敏感内容模糊保护")
                        .font(POTagsTheme.fontFootnoteMedium)
                }
                .foregroundStyle(Color.white.opacity(0.92))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Capsule(style: .continuous).fill(Color.black.opacity(0.52)))
            } else if asset.mediaKind == .video {
                VStack(spacing: 6) {
                    Image(systemName: "play.fill")
                        .font(POTagsTheme.iconActionLarge)
                        .foregroundStyle(Color.white)
                        .frame(width: 56, height: 56)
                        .background(Circle().fill(Color.black.opacity(0.48)))
                    if let dur = POTagsFormatters.videoDuration(asset.durationMs) {
                        Text(dur)
                            .font(POTagsTheme.fontCaptionSemibold)
                            .monospacedDigit()
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 3)
                            .background(Capsule(style: .continuous).fill(Color.black.opacity(0.52)))
                    }
                }
                .allowsHitTesting(false)
            } else if asset.mediaKind == .livePhoto {
                VStack {
                    HStack {
                        HStack(spacing: 4) {
                            Image(systemName: "livephoto")
                                .font(POTagsTheme.iconMicro)
                            Text("实况")
                                .font(POTagsTheme.fontMicro)
                        }
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule(style: .continuous).fill(Color.black.opacity(0.52)))
                        Spacer()
                    }
                    Spacer()
                }
                .padding(14)
                .allowsHitTesting(false)
            }
        }
        .frame(width: width, height: height)
        .clipped()
    }

    private func infoStrip(width: CGFloat, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Image(systemName: asset.mediaKind.systemSymbol)
                            .font(POTagsTheme.iconSmall)
                            .foregroundStyle(.secondary)
                        Text(mediaTypeLabel)
                            .font(POTagsTheme.fontMicro)
                            .foregroundStyle(.secondary)
                    }
                    Text(asset.primaryFilename)
                        .font(POTagsTheme.fontBodyStrong)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(.secondary)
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

                    if let camera = cameraLabel {
                        metaRow(symbol: "camera", label: "设备", value: camera)
                    }

                    if let location = asset.locationLabel, !location.isEmpty {
                        metaRow(symbol: "mappin.and.ellipse", label: "地点", value: location)
                    }

                    if asset.rating > 0 {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("评分")
                                .font(POTagsTheme.fontMicro)
                                .foregroundStyle(.tertiary)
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
                            Text("标签")
                                .font(POTagsTheme.fontMicro)
                                .foregroundStyle(.tertiary)
                            FlowLayout(spacing: 5) {
                                ForEach(combinedTags, id: \.self) { tag in
                                    Text(tag)
                                        .font(POTagsTheme.fontMicro)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(
                                            Capsule(style: .continuous)
                                                .fill(POTagsTheme.elevatedSurface(for: colorScheme))
                                        )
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
                Button {
                    onOpenDetail(asset.assetId)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(POTagsTheme.iconSmall)
                        Text("打开详情")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryActionButtonStyle())

                HStack(spacing: 8) {
                    Button {
                        Task { await store.toggleFavorite(assetId: asset.assetId) }
                    } label: {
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

                    Button {
                        Task { await store.revealInFinder(assetId: asset.assetId) }
                    } label: {
                        Image(systemName: "folder")
                            .font(POTagsTheme.iconRegular)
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
                Image(systemName: symbol)
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(.tertiary)
                Text(label)
                    .font(POTagsTheme.fontMicro)
                    .foregroundStyle(.tertiary)
            }
            Text(value)
                .font(POTagsTheme.fontFootnote)
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(2)
        }
    }

    private func cachedFastImage() -> CGImage? {
        guard let path = store.fastPreviewPath(for: asset.assetId) else { return nil }
        return ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: 1600, fallbackPixelSize: 360)
    }

    private func loadPreview() async {
        let targetId = asset.assetId
        loadedAssetId = targetId
        previewImage = cachedFastImage()
        try? await Task.sleep(for: .milliseconds(160))
        guard !Task.isCancelled, asset.assetId == targetId else { return }
        let path = await store.resolveLocalFilePath(for: targetId)
        guard !Task.isCancelled, asset.assetId == targetId else { return }
        if let path {
            let maxPx = asset.mediaKind == .video ? 960 : 1600
            let hi = await ThumbnailCache.shared.thumbnail(for: path, mediaKind: asset.mediaKind, maxPixelSize: maxPx, priority: .visible)
            guard !Task.isCancelled, asset.assetId == targetId else { return }
            if let hi { previewImage = hi }
        }
        if store.selectionState.validDetail(for: targetId) == nil { store.triggerSelectedAssetDetailRefresh() }
    }
}
