import SwiftUI
import POTagsCore

/// 照片墙底部上下文限定搜索提示与已脱机索引折叠抽屉：
/// - 在限定页面/范围搜索时提示当前生效范围，并提供一键切换完整全库搜索；
/// - 若当前视图/搜索范围存在被隔离的脱机条目，提供底部折叠条并在展开时呈现紧凑条目列表（含外置卷名徽标）。
struct PhotoGridScopedSearchFooter: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    @ViewState private var isOfflineExpanded: Bool = false

    private var offlineItems: [OfflineAssetRowItem] {
        store.offlineItemsInCurrentScope
    }

    private var shouldShowOfflineDrawer: Bool {
        !offlineItems.isEmpty
            && store.selection != .album("smart-offline")
            && store.gridFilter.source != .offline
    }

    var body: some View {
        let scopeLabel = store.activeSearchScopeBannerLabel
        if scopeLabel != nil || shouldShowOfflineDrawer {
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

                if shouldShowOfflineDrawer {
                    VStack(spacing: 8) {
                        Button {
                            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                                isOfflineExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "externaldrive.badge.minus")
                                    .font(POTagsTheme.iconSmall)
                                Text("已脱机索引（\(offlineItems.count) 项）")
                                    .font(POTagsTheme.fontFootnoteMedium)
                                    .monospacedDigit()
                                Image(systemName: isOfflineExpanded ? "chevron.up" : "chevron.down")
                                    .font(POTagsTheme.iconMicro)
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10, fillWhenIdle: false))

                        if isOfflineExpanded {
                            OfflineIndexCompactList(items: offlineItems) {
                                store.selectDestination(.album("smart-offline"))
                            }
                            .transition(.opacity)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 84)
            .onChange(of: store.selection) { _, _ in
                isOfflineExpanded = false
            }
            .onChange(of: offlineItems.isEmpty) { _, isEmpty in
                if isEmpty { isOfflineExpanded = false }
            }
        }
    }
}
