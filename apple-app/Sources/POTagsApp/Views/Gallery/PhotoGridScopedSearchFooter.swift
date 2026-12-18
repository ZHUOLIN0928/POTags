import SwiftUI
import POTagsCore

/// 照片墙底部上下文限定搜索提示与已脱机索引折叠条：
/// - 在限定页面/范围搜索时提示当前生效范围，并提供一键切换完整全库搜索；
/// - 若存在脱机条目，提供克制的底部折叠提示行。
struct PhotoGridScopedSearchFooter: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    @ViewState private var isOfflineExpanded: Bool = false

    private var offlineCount: Int {
        store.gridItems.reduce(0) { $0 + ($1.isOnline ? 0 : 1) }
    }

    var body: some View {
        let scopeLabel = store.activeSearchScopeBannerLabel
        if scopeLabel != nil || (offlineCount > 0 && store.selection != .album("smart-offline")) {
            VStack(spacing: 10) {
                if let scopeLabel {
                    HStack(spacing: 10) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(POTagsTheme.iconSmall)
                            .foregroundStyle(.secondary)
                        Text("已限定在\(scopeLabel)内搜索")
                            .font(POTagsTheme.fontFootnote)
                            .foregroundStyle(.secondary)
                        Button {
                            store.switchToFullLibrarySearch()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "magnifyingglass")
                                    .font(POTagsTheme.iconMicro)
                                Text("搜索全部图库")
                                    .font(POTagsTheme.fontFootnoteMedium)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 12, isSelected: true, fillWhenIdle: true))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                    )
                }

                if offlineCount > 0 && store.selection != .album("smart-offline") {
                    VStack(spacing: 6) {
                        Button {
                            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                                isOfflineExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "externaldrive.badge.minus")
                                    .font(POTagsTheme.iconSmall)
                                Text("已脱机索引（\(offlineCount) 项）")
                                    .font(POTagsTheme.fontFootnoteMedium)
                                Image(systemName: isOfflineExpanded ? "chevron.up" : "chevron.down")
                                    .font(POTagsTheme.iconMicro)
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10, fillWhenIdle: false))

                        if isOfflineExpanded {
                            HStack(spacing: 10) {
                                Text("上述脱机项的原片所在外置卷当前未连接，接入后将自动增量恢复联机。")
                                    .font(POTagsTheme.fontCaption)
                                    .foregroundStyle(.secondary)
                                Button("查看全部离线") {
                                    store.selectDestination(.album("smart-offline"))
                                }
                                .buttonStyle(InlineTextButtonStyle())
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
                            )
                            .transition(.opacity)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 84)
        }
    }
}
