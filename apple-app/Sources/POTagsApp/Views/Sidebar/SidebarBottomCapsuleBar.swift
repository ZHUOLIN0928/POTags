import SwiftUI
import AppKit

/// 侧边栏底部悬浮胶囊控制条：
/// - 左侧为资源库快速切换入口，右侧为紧凑全局后台进度环与系统设置按钮；
/// - 采用原生 `.regularMaterial` 胶囊表面与细描边，严禁在 Sidebar 内叠加液体玻璃。
public struct SidebarBottomCapsuleBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openSettings) private var openSettings
    @Bindable var store: AppStore

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        HStack(spacing: 4) {
            SidebarLibrarySwitcherRow(store: store)
                .frame(maxWidth: .infinity, alignment: .leading)

            BackgroundTasksFooterRow(store: store)

            Button {
                openSettings()
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Image(systemName: "gearshape")
                    .font(POTagsTheme.iconRegular)
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
            }
            .buttonStyle(GhostIconButtonStyle(size: 30))
            .help("设置 (⌘,)")
            .accessibilityLabel("设置")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule(style: .continuous))
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 0.75)
        )
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .padding(.top, 4)
    }
}
