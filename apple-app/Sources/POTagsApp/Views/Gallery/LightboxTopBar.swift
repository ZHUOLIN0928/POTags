import SwiftUI
import POTagsCore

/// 沉浸大图顶部通透液态玻璃悬浮控制栏（40pt 大气比例 + Clear Liquid Glass）
struct LightboxTopBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let asset: AssetSummary
    let currentIndex: Int
    let totalCount: Int
    let hasLiveVideo: Bool
    let isPlayingLivePhoto: Bool
    let isImmersivePreview: Bool
    let isSystemFullScreen: Bool
    let zoomScale: CGFloat
    let canRehideSensitive: Bool
    let canMarkPrivacySafe: Bool
    let activeLUT: DiscoveredLUTItem?
    let isLUTEnabled: Bool
    let detectedColorProfile: DetectedMediaColorProfile?
    let searchMatch: AssetSearchMatch?
    let onClose: () -> Void
    let onToggleImmersive: () -> Void
    let onToggleFullscreen: () -> Void
    let onResetZoom: () -> Void
    let onToggleLivePhoto: () -> Void
    let onToggleLUT: () -> Void
    let onSelectLUT: (DiscoveredLUTItem?) -> Void
    let onRehideSensitive: () -> Void
    let onSpacePressed: () -> Void

    @ViewState private var showMorePopover: Bool = false

    var body: some View {
        ZStack {
            TopBarWindowDragGuard()
                .frame(height: 52)

            GlassEffectContainer(spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                HStack(spacing: 8) {
                    Button(action: onClose) {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.left")
                                .font(POTagsTheme.iconSmall)
                            Text("返回")
                                .font(POTagsTheme.fontBodyMedium)
                        }
                        .padding(.leading, 12)
                        .padding(.trailing, 16)
                    }
                    .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                    .fixedSize()
                    .help("返回照片墙 (Esc)")
                    .keyboardShortcut(.escape, modifiers: [])

                    if hasLiveVideo {
                        let liveHit = searchMatch?.matchedBadges.contains(.livePhoto) == true
                        Button(action: onToggleLivePhoto) {
                            HStack(spacing: 5) {
                                Image(systemName: isPlayingLivePhoto ? "livephoto.play" : "livephoto")
                                    .font(POTagsTheme.iconRegular)
                                Text(isPlayingLivePhoto ? "播放中" : "实况")
                                    .font(POTagsTheme.fontBodyMedium)
                            }
                            .foregroundStyle(liveHit ? POTagsTheme.searchHighlightInk : Color.primary)
                            .padding(.horizontal, 14)
                            .frame(height: 40)
                            .background(liveHit ? Capsule(style: .continuous).fill(POTagsTheme.searchHighlightYellow) : nil)
                        }
                        .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                        .fixedSize()
                        .help("播放实况照片 (空格)")
                        .transition(.opacity)
                    }

                    LightboxModeControls(
                        store: store,
                        asset: asset,
                        activeLUT: activeLUT,
                        isLUTActive: isLUTEnabled && activeLUT != nil,
                        detectedColorProfile: detectedColorProfile,
                        onToggleGlobalLUT: onToggleLUT,
                        onSelectLUT: onSelectLUT
                    )

                    if zoomScale > 1.05 {
                        Button(action: onResetZoom) {
                            Text(String(format: "%.1f×", zoomScale))
                                .font(POTagsTheme.fontFootnoteMedium)
                                .monospacedDigit()
                                .padding(.horizontal, 12)
                        }
                        .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                        .fixedSize()
                        .help("还原缩放 (⌘0)")
                        .transition(.opacity)
                    }
                }

                Spacer(minLength: 10)

                let metaHit = searchMatch?.matchedBadges.contains(.metadata) == true
                VStack(spacing: 0) {
                    Text(asset.primaryFilename)
                        .font(POTagsTheme.fontFootnoteMedium.weight(.semibold))
                        .foregroundStyle(metaHit ? POTagsTheme.searchHighlightInk : Color.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 5) {
                        Text(POTagsFormatters.displayDate(asset.capturedAt))
                        if totalCount > 0 {
                            Text("·")
                            Text("\(currentIndex + 1) / \(totalCount)")
                                .numericRollTransition()
                                .animation(POTagsTheme.springHover, value: currentIndex)
                        }
                    }
                    .font(POTagsTheme.fontMicro)
                    .monospacedDigit()
                    .foregroundStyle(metaHit ? POTagsTheme.searchHighlightInk.opacity(0.72) : Color.secondary)
                    .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .frame(height: 40)
                .background(metaHit ? Capsule(style: .continuous).fill(POTagsTheme.searchHighlightYellow) : nil)
                .nativeLiquidGlassCapsule(interactive: false, clear: metaHit)
                .layoutPriority(0)
                .allowsHitTesting(false)

                Spacer(minLength: 10)

                HStack(alignment: .center, spacing: 2) {
                    let favHit = searchMatch?.matchedBadges.contains(.favorite) == true
                    Button {
                        Task { await store.toggleFavorite(assetId: asset.assetId) }
                    } label: {
                        Image(systemName: asset.isFavorite ? "heart.fill" : "heart")
                            .font(POTagsTheme.iconRegular)
                            .foregroundStyle(
                                favHit
                                    ? POTagsTheme.searchHighlightInk
                                    : (asset.isFavorite ? Color.red : POTagsTheme.primaryText(for: colorScheme))
                            )
                            .frame(width: 26, height: 26)
                            .background(favHit ? Circle().fill(POTagsTheme.searchHighlightYellow) : nil)
                            .symbolEffect(.bounce, value: asset.isFavorite)
                    }
                    .buttonStyle(ToolbarIconButtonStyle())
                    .help(asset.isFavorite ? "取消收藏 (F)" : "收藏 (F)")
                    .keyboardShortcut("f", modifiers: [])

                    if canRehideSensitive {
                        Button(action: onRehideSensitive) {
                            Image(systemName: "eye.slash")
                                .font(POTagsTheme.iconRegular)
                                .frame(width: 20, height: 20)
                        }
                        .buttonStyle(ToolbarIconButtonStyle())
                        .help("恢复敏感内容模糊保护")
                    }

                    Button(action: onToggleImmersive) {
                        Image(systemName: "rectangle.center.inset.filled")
                            .font(POTagsTheme.iconRegular)
                            .foregroundStyle(isImmersivePreview ? Color.accentColor : Color.primary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(ToolbarIconButtonStyle(isActive: isImmersivePreview))
                    .help(isImmersivePreview ? "关闭沉浸预览" : "开启沉浸预览（无边框氛围模式）")

                    Button(action: onToggleFullscreen) {
                        Image(systemName: isSystemFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .font(POTagsTheme.iconRegular)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(ToolbarIconButtonStyle(isActive: isSystemFullScreen))
                    .help(isSystemFullScreen ? "退出全屏" : "全屏预览")

                    Button {
                        showMorePopover.toggle()
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(POTagsTheme.iconRegular)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(ToolbarIconButtonStyle(isActive: showMorePopover))
                    .help("更多操作（相簿 / 保险箱 / 导出）")
                    .overlay(alignment: .bottom) {
                        Color.clear
                            .frame(width: 1, height: 1)
                            .offset(y: 8)
                            .popover(isPresented: $showMorePopover, arrowEdge: .bottom) {
                                lightboxMorePopover
                            }
                    }

                    Button {
                        withAnimation(POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion)) {
                            store.showInspector.toggle()
                        }
                    } label: {
                        Image(systemName: "sidebar.right")
                            .font(POTagsTheme.iconRegular)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(ToolbarIconButtonStyle(isActive: store.showInspector))
                    .help("信息检视器 (⌘I)")
                }
                .padding(.horizontal, 4)
                .frame(height: 40)
                .fixedSize(horizontal: true, vertical: false)
                .nativeLiquidGlassCapsule(interactive: false, clear: false)
                .background {
                    Button("", action: onSpacePressed)
                        .buttonStyle(GhostIconButtonStyle(size: 1))
                        .opacity(0)
                        .allowsHitTesting(false)
                        .keyboardShortcut(.space, modifiers: [])
                }
            }
        }
        }
    }

    private var lightboxMorePopover: some View {
        VStack(alignment: .leading, spacing: 4) {
            popoverRow(title: "导出原图...", symbol: "square.and.arrow.up") {
                showMorePopover = false
                store.exportInitialTab = 0
                store.showExportSheet = true
            }
            popoverRow(title: "移入私密保险箱", symbol: "lock.fill") {
                showMorePopover = false
                Task { await store.requestMoveAssetsToVault([asset.assetId]) }
            }
            if canMarkPrivacySafe {
                popoverRow(title: "标记为安全", symbol: "checkmark.shield") {
                    showMorePopover = false
                    Task { await store.markAssetsPrivacySafe([asset.assetId]) }
                }
            }
            popoverRow(title: "在访达中显示", symbol: "folder") {
                showMorePopover = false
                Task { await store.revealInFinder(assetId: asset.assetId) }
            }

            Divider().opacity(0.4).padding(.vertical, 4)

            Text("添加到相簿")
                .font(POTagsTheme.fontMicro)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.bottom, 2)

            ForEach(store.userAlbums.prefix(6)) { album in
                popoverRow(title: album.title, symbol: album.systemSymbol) {
                    showMorePopover = false
                    Task { await store.addAssets([asset.assetId], toAlbum: album.albumId) }
                }
            }
            popoverRow(title: "新建相簿...", symbol: "plus") {
                showMorePopover = false
                store.addToAlbumTargetAssetIds = [asset.assetId]
                store.showNewAlbumSheet = true
            }
        }
        .padding(10)
        .frame(width: 216)
    }

    private func popoverRow(title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(POTagsTheme.iconSmall)
                    .foregroundStyle(.secondary)
                    .frame(width: 18)
                Text(title)
                    .font(POTagsTheme.fontBody)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, fillWhenIdle: false))
    }
}

struct LightboxImmersiveExitBar: View {
    let onExit: () -> Void

    var body: some View {
        VStack {
            HStack {
                Spacer()
                Button(action: onExit) {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(POTagsTheme.iconRegular)
                }
                .buttonStyle(FloatingGlassControlButtonStyle(isCircle: true, size: 40))
                .help("退出全屏 (Esc)")
            }
            .padding(.trailing, 18)
            .padding(.top, 14)
            Spacer()
        }
    }
}

struct LightboxDirectionalArrows: View {
    let canGoPrev: Bool
    let canGoNext: Bool
    let onPrev: () -> Void
    let onNext: () -> Void

    var body: some View {
        GlassEffectContainer(spacing: 12) {
            HStack {
                if canGoPrev {
                    Button(action: onPrev) {
                        Image(systemName: "chevron.left")
                            .font(POTagsTheme.iconMedium)
                    }
                    .buttonStyle(FloatingGlassControlButtonStyle(isCircle: true, size: 42))
                    .help("上一张 (←)")
                    .keyboardShortcut(.leftArrow, modifiers: [])
                }

                Spacer()

                if canGoNext {
                    Button(action: onNext) {
                        Image(systemName: "chevron.right")
                            .font(POTagsTheme.iconMedium)
                    }
                    .buttonStyle(FloatingGlassControlButtonStyle(isCircle: true, size: 42))
                    .help("下一张 (→)")
                    .keyboardShortcut(.rightArrow, modifiers: [])
                }
            }
            .padding(.horizontal, 18)
        }
    }
}

struct LightboxHiddenShortcutBridge: View {
    let canGoPrev: Bool
    let canGoNext: Bool
    let onEscape: () -> Void
    let onPrev: () -> Void
    let onNext: () -> Void
    let onSpace: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Button("", action: onEscape)
                .buttonStyle(GhostIconButtonStyle(size: 1))
                .keyboardShortcut(.escape, modifiers: [])

            Button("") {
                guard canGoPrev else { return }
                onPrev()
            }
            .buttonStyle(GhostIconButtonStyle(size: 1))
            .keyboardShortcut(.leftArrow, modifiers: [])

            Button("") {
                guard canGoNext else { return }
                onNext()
            }
            .buttonStyle(GhostIconButtonStyle(size: 1))
            .keyboardShortcut(.rightArrow, modifiers: [])

            Button("", action: onSpace)
                .buttonStyle(GhostIconButtonStyle(size: 1))
                .keyboardShortcut(.space, modifiers: [])
        }
        .opacity(0)
        .allowsHitTesting(false)
    }
}
