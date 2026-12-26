import SwiftUI
import POTagsCore

/// 私密保险箱专属工作区视图（首次启用 -> 锁定态认证 -> 解锁后独立解密浏览与无损还原）
public struct PrivateVaultView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let leadingSafeInset: CGFloat

    @ViewState private var containerWidth: CGFloat = 1040
    @ViewState private var showRecoveryKeySheet: Bool = false

    public init(store: AppStore, leadingSafeInset: CGFloat = 0) {
        self.store = store
        self.leadingSafeInset = leadingSafeInset
    }

    private var columns: [GridItem] {
        let usable = max(240, containerWidth - 24)
        let count = max(2, Int((usable + 4) / (store.gridItemSize + 4)))
        return Array(repeating: GridItem(.flexible(), spacing: 4), count: count)
    }

    private var vaultPhaseKey: String {
        if !store.vaultState.isConfigured { return "setup" }
        if store.vaultState.isLocked { return "locked" }
        return "unlocked"
    }

    public var body: some View {
        let vaultState = store.vaultState
        ZStack(alignment: .top) {
            POTagsTheme.canvas(for: colorScheme)
                .ignoresSafeArea()

            ZStack {
                if !vaultState.isConfigured {
                    VaultSetupPanel(store: store, vaultState: vaultState, onCancel: nil)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.top, 52)
                        .transition(.opacity)
                } else if vaultState.isLocked {
                    VaultUnlockPanel(store: store, vaultState: vaultState, subtitle: nil, onCancel: nil)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.top, 52)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.96).combined(with: .opacity))
                } else {
                    unlockedVaultContent(vaultState: vaultState)
                        .transition(reduceMotion ? .opacity : .scale(scale: 1.02).combined(with: .opacity))
                }
            }
            .id(vaultPhaseKey)
            .animation(POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion), value: vaultPhaseKey)

            vaultHeaderBar(vaultState: vaultState)

            if let previewId = vaultState.activeVaultLightboxAssetId,
               let asset = vaultState.items.first(where: { $0.assetId == previewId }) {
                vaultPreviewOverlay(asset: asset, vaultState: vaultState)
                    .zIndex(40)
                    .transition(.opacity)
            }
        }
        .animation(POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion), value: vaultState.activeVaultLightboxAssetId)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { w in
            if w > 240 && abs(containerWidth - w) > 2 { containerWidth = w }
        }
        .task {
            await store.refreshVaultStatus()
            if !store.vaultState.isLocked {
                await store.refreshVaultItems()
            }
        }
        .sheet(isPresented: $showRecoveryKeySheet) {
            VaultRecoveryKeySheet(store: store) {
                showRecoveryKeySheet = false
            }
        }
        .onChange(of: vaultState.isLocked) { _, locked in
            if locked { showRecoveryKeySheet = false }
        }
    }

    private func vaultHeaderBar(vaultState: VaultState) -> some View {
        ZStack(alignment: .top) {
            ProgressiveTopEdgeBlur(height: 92)
            TopBarWindowDragGuard().frame(height: 68)

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("私密保险箱")
                        .font(POTagsTheme.fontTitle2)
                        .tracking(-0.4)
                    Text(headerSubtitle(vaultState: vaultState))
                        .font(POTagsTheme.fontFootnote)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .allowsHitTesting(false)

                Spacer()

                if vaultState.isConfigured && !vaultState.isLocked {
                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            if vaultState.isVaultMultiSelectMode && !vaultState.selectedVaultAssetIds.isEmpty {
                                Button {
                                    let ids = Array(vaultState.selectedVaultAssetIds)
                                    Task { await store.moveAssetsOutOfVault(ids) }
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "arrow.uturn.backward")
                                            .font(POTagsTheme.iconSmall)
                                        Text("移出还原 (\(vaultState.selectedVaultAssetIds.count))")
                                            .font(POTagsTheme.fontBodyMedium)
                                            .monospacedDigit()
                                    }
                                    .padding(.horizontal, 14)
                                }
                                .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                                .transition(reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
                            }

                            if !vaultState.items.isEmpty {
                                Button {
                                    withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                                        vaultState.isVaultMultiSelectMode.toggle()
                                        if !vaultState.isVaultMultiSelectMode {
                                            vaultState.selectedVaultAssetIds.removeAll()
                                        }
                                    }
                                } label: {
                                    Text(vaultState.isVaultMultiSelectMode ? "完成" : "选择")
                                        .font(POTagsTheme.fontBodyMedium)
                                        .padding(.horizontal, 14)
                                }
                                .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                            }

                            if store.isUsingRealEncryptedVault {
                                Button {
                                    showRecoveryKeySheet = true
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "key.fill")
                                            .font(POTagsTheme.iconSmall)
                                        Text("恢复密钥")
                                            .font(POTagsTheme.fontBodyMedium)
                                    }
                                    .padding(.horizontal, 14)
                                }
                                .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                                .help("查看、生成或轮换恢复密钥")
                            }

                            Button {
                                Task { await store.lockVault() }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "lock.fill")
                                        .font(POTagsTheme.iconSmall)
                                    Text("立即锁定")
                                        .font(POTagsTheme.fontBodyMedium)
                                }
                                .padding(.horizontal, 14)
                            }
                            .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                            .help("立即清零密钥并锁定保险箱")
                        }
                    }
                }
            }
            .padding(.leading, 20 + leadingSafeInset)
            .padding(.trailing, 20)
            .padding(.top, 14)
        }
    }

    private func unlockedVaultContent(vaultState: VaultState) -> some View {
        Group {
            if vaultState.items.isEmpty {
                POTagsEmptyStateView(
                    symbol: "lock.open",
                    title: "私密保险箱为空",
                    subtitle: "在照片墙右键、多选操作条、大图菜单或「待检私密建议」中选择「移入私密保险箱」，即可单独加密存放。",
                    primaryActionTitle: "前往待检私密建议",
                    primaryAction: { store.selectDestination(.album("smart-privacy-review")) },
                    secondaryActionTitle: "前往全部照片",
                    secondaryAction: { store.selectDestination(.allPhotos) }
                )
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 4) {
                        ForEach(vaultState.gridItems) { item in
                            vaultGridCell(item: item, vaultState: vaultState)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 76)
                    .padding(.bottom, 40)
                }
                .nativeSoftTopEdgeBlur()
                .forceOverlayScrollbars(topInset: 64)
            }
        }
    }

    private func vaultGridCell(item: AssetGridItem, vaultState: VaultState) -> some View {
        let isSelected = vaultState.selectedVaultAssetIds.contains(item.assetId)
        let previewPath = vaultState.previewPathsByAssetId[item.assetId] ?? item.filePath
        return Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                AsyncThumbnailView(
                    filePath: previewPath,
                    mediaKind: item.mediaKind,
                    isOnline: true,
                    maxPixelSize: store.thumbnailBucketPixelSize
                )
            }
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(alignment: .topLeading) {
                if vaultState.isVaultMultiSelectMode {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(POTagsTheme.iconRegular)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.white.opacity(0.92))
                        .background(Circle().fill(isSelected ? Color.white : Color.black.opacity(0.35)))
                        .padding(6)
                        .symbolEffect(.bounce, value: isSelected)
                }
            }
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if vaultState.isVaultMultiSelectMode {
                    if isSelected {
                        vaultState.selectedVaultAssetIds.remove(item.assetId)
                    } else {
                        vaultState.selectedVaultAssetIds.insert(item.assetId)
                    }
                } else {
                    Task {
                        _ = await store.fetchVaultPreviewPath(assetId: item.assetId)
                        vaultState.activeVaultLightboxAssetId = item.assetId
                    }
                }
            }
            .contextMenu {
                Button("查看原图") {
                    Task {
                        _ = await store.fetchVaultPreviewPath(assetId: item.assetId)
                        vaultState.activeVaultLightboxAssetId = item.assetId
                    }
                }
                Button("移出并还原至原路径") {
                    Task { await store.moveAssetsOutOfVault([item.assetId]) }
                }
            }
    }

    private func vaultPreviewOverlay(asset: AssetSummary, vaultState: VaultState) -> some View {
        let path = vaultState.previewPathsByAssetId[asset.assetId]
        return ZStack {
            POTagsTheme.canvas(for: colorScheme)
                .ignoresSafeArea()

            if let path {
                AsyncThumbnailView(
                    filePath: path,
                    mediaKind: asset.mediaKind,
                    isOnline: true,
                    maxPixelSize: 2048
                )
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(36)
            } else {
                ProgressView()
            }

            VStack {
                HStack(spacing: 10) {
                    Button {
                        vaultState.activeVaultLightboxAssetId = nil
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "chevron.left").font(POTagsTheme.iconSmall)
                            Text("返回保险箱").font(POTagsTheme.fontBodyMedium)
                        }
                        .padding(.horizontal, 14)
                    }
                    .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                    .keyboardShortcut(.escape, modifiers: [])

                    Spacer()

                    Text(asset.primaryFilename)
                        .font(POTagsTheme.fontFootnoteMedium)
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .nativeLiquidGlassCapsule(interactive: false, clear: false)

                    Spacer()

                    Button {
                        Task { await store.moveAssetsOutOfVault([asset.assetId]) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.uturn.backward").font(POTagsTheme.iconSmall)
                            Text("移出还原").font(POTagsTheme.fontBodyMedium)
                        }
                        .padding(.horizontal, 14)
                    }
                    .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                }
                .padding(.leading, 20 + leadingSafeInset)
                .padding(.trailing, 20)
                .padding(.top, 14)

                Spacer()
            }
        }
    }

    private func headerSubtitle(vaultState: VaultState) -> String {
        if !vaultState.isConfigured { return "未启用 · 仅本地加密" }
        if vaultState.isLocked { return "已锁定 · \(vaultState.vaultedCount) 项" }
        return "已解锁 · \(vaultState.items.count) 项"
    }
}
