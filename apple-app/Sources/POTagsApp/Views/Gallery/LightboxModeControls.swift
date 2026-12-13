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

    private var lutButtonTitle: String {
        if isLUTActive {
            return "LUT 已还原"
        }
        if detectedColorProfile?.isLogFootage == true {
            return store.preferences.enableAutoLUTRestore ? "Log 待匹配" : "原片 Log"
        }
        return store.preferences.enableAutoLUTRestore ? "自动 LUT" : "LUT 关"
    }

    var body: some View {
        if activeLUT != nil || detectedColorProfile?.isLogFootage == true || !store.lutState.discoveredLUTs.isEmpty {
            HStack(spacing: 0) {
                Button(action: onToggleGlobalLUT) {
                    HStack(spacing: 5) {
                        Image(systemName: "camera.filters")
                            .font(POTagsTheme.iconSmall)
                            .foregroundStyle(isLUTActive ? Color.accentColor : Color.primary)
                        Text(lutButtonTitle)
                            .font(POTagsTheme.fontFootnoteMedium)
                            .foregroundStyle(isLUTActive ? Color.accentColor : Color.primary)
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 8)
                    .frame(height: 40)
                }
                .buttonStyle(GhostIconButtonStyle(size: 40))
                .help(store.preferences.enableAutoLUTRestore
                      ? "全局 LUT 还原模式已开启（点击切换为关闭，查看 Log 原片）"
                      : "全局 LUT 还原模式已关闭（点击开启，自动检测并还原 Log 画面）")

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
        }
    }
}
