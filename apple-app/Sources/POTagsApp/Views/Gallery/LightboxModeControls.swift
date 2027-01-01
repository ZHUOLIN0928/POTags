import SwiftUI
import POTagsCore

/// 大图顶部「全局 LUT 色彩还原模式」悬浮控制胶囊
struct LightboxModeControls: View {
    @Bindable var store: AppStore
    let asset: AssetSummary
    let activeLUT: DiscoveredLUTItem?
    let isLUTActive: Bool
    let detectedColorProfile: DetectedMediaColorProfile?
    let onToggleGlobalLUT: () -> Void
    let onSelectLUT: (DiscoveredLUTItem?) -> Void

    @ViewState private var showLUTPopover: Bool = false

    private var isLUTBusy: Bool {
        store.lutState.isBusy(for: asset.assetId)
    }

    private var lutButtonTitle: String {
        if isLUTBusy && !isLUTActive {
            return "还原中…"
        }
        if isLUTActive {
            return "自动还原"
        }
        return "原片色彩"
    }

    private var lutHelpText: String {
        if isLUTBusy && !isLUTActive {
            return "正在检测拍摄设备并应用 3D LUT 色彩还原…"
        }
        if isLUTActive {
            let name = activeLUT?.name ?? "LUT"
            return "已应用 \(name)（点击切换为原片色彩）"
        }
        if detectedColorProfile?.isLogFootage == true {
            return activeLUT != nil
                ? "检测到 Log 灰片（点击开启自动还原）"
                : "检测到 Log 灰片但未匹配到 LUT（点击选择或下载 LUT）"
        }
        return "当前显示原片色彩（点击浏览或手动应用 LUT）"
    }

    var body: some View {
        if activeLUT != nil || detectedColorProfile != nil || isLUTBusy || !store.lutState.discoveredLUTs.isEmpty {
            HStack(spacing: 0) {
                Button(action: onToggleGlobalLUT) {
                    HStack(spacing: 5) {
                        if isLUTBusy && !isLUTActive {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "camera.filters")
                                .font(POTagsTheme.iconSmall)
                                .foregroundStyle(isLUTActive ? Color.accentColor : Color.primary)
                        }
                        Text(lutButtonTitle)
                            .font(POTagsTheme.fontFootnoteMedium)
                            .foregroundStyle(isLUTActive ? Color.accentColor : Color.primary)
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 8)
                    .frame(height: 40)
                }
                .buttonStyle(GhostIconButtonStyle(size: 40))
                .help(lutHelpText)

                Divider()
                    .frame(height: 16)
                    .opacity(0.35)

                Button {
                    showLUTPopover.toggle()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(POTagsTheme.iconMicro)
                        .frame(width: 28, height: 40)
                }
                .buttonStyle(GhostIconButtonStyle(size: 28))
                .help("按设备分组浏览、搜索或切换 LUT")
                .popover(isPresented: $showLUTPopover, arrowEdge: .bottom) {
                    LightboxLUTPopover(
                        store: store,
                        profile: detectedColorProfile,
                        activeLUT: activeLUT,
                        isLUTActive: isLUTActive,
                        onSelectLUT: { chosen in
                            onSelectLUT(chosen)
                            showLUTPopover = false
                        }
                    )
                }
            }
            .frame(height: 40)
            .fixedSize()
            .nativeLiquidGlassCapsule(interactive: true, clear: false)
            .onChange(of: store.lutState.openPopoverRequestNonce) { _, _ in
                if store.lutState.openPopoverTargetAssetId == asset.assetId {
                    showLUTPopover = true
                }
            }
        }
    }
}
