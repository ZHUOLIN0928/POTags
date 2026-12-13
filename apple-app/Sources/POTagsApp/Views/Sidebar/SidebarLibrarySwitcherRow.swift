import SwiftUI
import POTagsCore

/// 侧边栏左下角当前资源库切换入口（仿 Obsidian Vault Switcher）：
/// - 严禁 Glass-on-Glass：使用与窗口曲率匹配的克制无玻璃紧凑行；
/// - 独立观察 `daemonBridge` 状态灯，点击即打开「资源库管理器」。
public struct SidebarLibrarySwitcherRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        let daemon = store.daemonBridge
        let hasError = daemon.lastDaemonError != nil
        let isHealthy = store.rpcConnected && !hasError
        let dotColor: Color = hasError ? .red : (isHealthy ? .green : .orange)
        let subtitle: String = {
            if hasError {
                return "引擎异常 · 点击查看与切换"
            }
            return POTagsFormatters.shortPathDisplay(store.activeLibraryDbDir)
        }()

        Button {
            store.showLibraryManagerSheet = true
        } label: {
            HStack(spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: "books.vertical")
                        .font(POTagsTheme.iconMedium)
                        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                        .frame(width: 20, height: 20)

                    Circle()
                        .fill(dotColor)
                        .frame(width: 7, height: 7)
                        .overlay(
                            Circle()
                                .stroke(POTagsTheme.surface(for: colorScheme), lineWidth: 1.2)
                        )
                        .offset(x: 2, y: 2)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(store.activeLibraryName)
                        .font(POTagsTheme.fontFootnoteMedium)
                        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(POTagsTheme.fontMicro)
                        .foregroundStyle(hasError ? Color.red : POTagsTheme.secondaryText(for: colorScheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.up.chevron.down")
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 14, isSelected: store.showLibraryManagerSheet, fillWhenIdle: true))
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .padding(.top, 2)
        .help("切换、新建或管理资源库与已链接原图目录 (⌘⇧O)")
        .accessibilityLabel("资源库管理器：当前资源库 \(store.activeLibraryName)")
    }
}
