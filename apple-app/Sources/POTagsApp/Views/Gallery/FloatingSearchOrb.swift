import SwiftUI
import POTagsCore

/// 照片库右下角悬浮自适应液态玻璃搜索球（搜索范围胶囊 + 单一 × 按钮 + 随输入字数自然弹簧扩宽）
struct FloatingBottomSearchOrb: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    @ViewState private var isExpanded: Bool = false
    @FocusState private var isFocused: Bool
    @Namespace private var scopeThumbNS
    var onExpandedChanged: ((Bool) -> Void)? = nil

    private var placeholderText: String {
        switch store.searchHighlightState.scope {
        case .all: return "搜索画面、场景、文字或人物"
        case .semantic: return "搜场景或画面（如 太阳、海边）"
        case .text: return "搜索图片中的文字"
        case .filename: return "搜索文件名"
        case .people: return "搜索人物姓名"
        case .object: return "搜索画面中的物体"
        }
    }

    var body: some View {
        let expanded = isExpanded || !store.searchText.isEmpty
        VStack(alignment: .trailing, spacing: 8) {
            if expanded {
                searchScopeBar
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .move(edge: .bottom)
                                .combined(with: .scale(scale: 0.96, anchor: .bottomTrailing))
                                .combined(with: .opacity)
                    )
            }

            HStack(spacing: 4) {
                if expanded {
                    ZStack(alignment: .leading) {
                        Text(store.searchText.isEmpty ? placeholderText : store.searchText + "  ")
                            .font(POTagsTheme.fontBody)
                            .lineLimit(1)
                            .opacity(0)
                            .allowsHitTesting(false)

                        // 独立静态占位文案：彻底避免点击聚焦时占位文字闪灰与光标变浅
                        if store.searchText.isEmpty {
                            Text(placeholderText)
                                .font(POTagsTheme.fontBody)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .allowsHitTesting(false)
                        }

                        TextField("", text: $store.searchText)
                            .textFieldStyle(.plain)
                            .font(POTagsTheme.fontBody)
                            .foregroundStyle(.primary)
                            .focused($isFocused)
                            .onChange(of: store.searchText) { _, _ in
                                store.scheduleSearchRefresh()
                            }
                            .onExitCommand {
                                collapseAndClear()
                            }
                    }
                    .frame(minWidth: 172, maxWidth: 340, alignment: .leading)
                    .padding(.leading, 16)
                    .transition(.opacity)
                }

                Button {
                    if expanded {
                        collapseAndClear()
                    } else {
                        withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                            isExpanded = true
                        }
                        Task {
                            await Task.yield()
                            isFocused = true
                        }
                    }
                } label: {
                    Image(systemName: expanded ? "xmark" : "magnifyingglass")
                        .font(POTagsTheme.iconMedium)
                }
                .buttonStyle(ToolbarIconButtonStyle(isActive: false))
                .frame(width: 44, height: 44)
                .help(expanded ? "收起并清空搜索 (Esc)" : "搜索照片 (⌘F)")
            }
            .frame(height: 44)
            .fixedSize(horizontal: true, vertical: false)
            .nativeLiquidGlassCapsule(interactive: true, clear: false)
        }
        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: "\(expanded)-\(store.searchHighlightState.scope.rawValue)-\(store.searchText.count)")
        .onChange(of: expanded) { _, nowExpanded in
            onExpandedChanged?(nowExpanded)
        }
        .onChange(of: store.searchFocusTrigger) { _, _ in
            guard store.canSearchCurrentView else { return }
            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                isExpanded = true
                isFocused = true
            }
        }
    }

    private var searchScopeBar: some View {
        GlassEffectContainer(spacing: 2) {
            HStack(spacing: 2) {
                ForEach(SearchScope.allCases) { scope in
                    let isSelected = store.searchHighlightState.scope == scope
                    Button {
                        selectScope(scope)
                    } label: {
                        Text(scope.rawValue)
                            .font(isSelected ? POTagsTheme.fontCaptionSemibold : POTagsTheme.fontCaption)
                            .foregroundStyle(
                                isSelected
                                    ? POTagsTheme.primaryText(for: colorScheme)
                                    : POTagsTheme.primaryText(for: colorScheme).opacity(0.76)
                            )
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background {
                                if isSelected {
                                    Capsule(style: .continuous)
                                        .fill(
                                            colorScheme == .dark
                                                ? Color.white.opacity(0.20)
                                                : Color.white.opacity(0.92)
                                        )
                                        .overlay(
                                            Capsule(style: .continuous)
                                                .strokeBorder(
                                                    colorScheme == .dark
                                                        ? Color.white.opacity(0.14)
                                                        : Color.black.opacity(0.06),
                                                    lineWidth: 0.5
                                                )
                                        )
                                        .matchedGeometryEffect(id: "searchScopeThumb", in: scopeThumbNS)
                                }
                            }
                    }
                    .buttonStyle(QuietSegmentButtonStyle(isSelected: isSelected))
                    .help("仅搜索「\(scope.rawValue)」")
                }
            }
            .padding(3)
            .nativeLiquidGlassCapsule(interactive: true, clear: false)
        }
    }

    private func selectScope(_ scope: SearchScope) {
        guard store.searchHighlightState.scope != scope else { return }
        withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
            store.searchHighlightState.scope = scope
        }
        if !store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            store.triggerAssetsRefresh()
        }
    }

    private func collapseAndClear() {
        withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
            isExpanded = false
            isFocused = false
            let hadText = !store.searchText.isEmpty
            store.searchHighlightState.scope = .all
            if hadText {
                store.searchText = ""
                store.triggerAssetsRefresh()
            }
        }
    }
}
